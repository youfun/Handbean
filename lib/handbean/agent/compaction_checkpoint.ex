defmodule Handbean.Agent.CompactionCheckpoint do
  @moduledoc false

  alias Handbean.Agent.Message
  alias Handbean.ConversationTranscriptStore
  alias Handbean.Utils.SafeMap

  @content_type "model_compaction"
  @current_version 2
  @supported_versions [1, 2]
  @fact_tools ~w(edit write bash job_status job_write job_cancel)
  @max_fact_error 500
  @max_fact_bytes 16_000
  @max_facts 32
  @max_input_bytes 4_000
  @max_inputs 16
  @max_total_input_bytes 16_000
  @job_states ~w(pending running cancelling completed succeeded failed cancelled interrupted timeout unknown)a
  @stable_fields ~w(
    id role content content_type message_type attachments raw_content images status phase
    tool_use_id tool_name tool_status input output tool_error content_blocks direct_command
    consumption consumed_run_id agent_response_status runtime_context
  )

  @spec precheck(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def precheck(conversation_id, event, opts \\ [])
      when is_binary(conversation_id) and is_map(event) and is_list(opts) do
    with false <- event[:context_edited] == true,
         {:ok, entries} <- ConversationTranscriptStore.list(conversation_id, opts) do
      precheck_entries(entries, event)
    else
      true -> {:error, :context_edited}
      {:error, _reason} = error -> error
    end
  end

  @spec precheck_entries([map()], map()) :: :ok | {:error, term()}
  def precheck_entries(entries, event) when is_list(entries) and is_map(event) do
    with false <- event[:context_edited] == true,
         {:ok, _provenance} <- validate_provenance(entries, event) do
      :ok
    else
      true -> {:error, :context_edited}
      {:error, _reason} = error -> error
    end
  end

  @spec persist(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def persist(conversation_id, event, opts)
      when is_binary(conversation_id) and is_map(event) and is_list(opts) do
    with false <- event[:context_edited] == true,
         {:ok, entries} <- ConversationTranscriptStore.list(conversation_id, opts),
         {:ok, checkpoint} <- build_entry(entries, event),
         {:ok, persisted} <- ConversationTranscriptStore.append(conversation_id, checkpoint, opts) do
      {:ok, persisted}
    else
      true -> {:error, :context_edited}
      {:error, _reason} = error -> error
    end
  end

  @spec checkpoint?(map()) :: boolean()
  def checkpoint?(%{"content_type" => @content_type, "version" => version})
      when version in @supported_versions,
      do: true

  def checkpoint?(_entry), do: false

  @spec valid?(map(), [map()]) :: boolean()
  def valid?(checkpoint, entries) do
    with true <- checkpoint?(checkpoint),
         true <- checkpoint_follows_boundary?(checkpoint, entries),
         {:ok, source} <-
           source_entries(
             entries,
             checkpoint["first_entry_id"],
             checkpoint["covered_through_id"]
           ),
         true <- checkpoint_source_valid?(checkpoint, source),
         true <- no_unconsumed_direct_observation?(source),
         true <- checkpoint_projection_valid?(checkpoint, source) do
      checkpoint["source_count"] == length(source) and
        checkpoint["source_digest"] == digest(source)
    else
      _ -> false
    end
  end

  @spec projection([map()]) :: {:ok, map()} | :none
  def projection(entries) when is_list(entries) do
    checkpoint =
      entries
      |> Enum.reverse()
      |> Enum.find(&valid?(&1, entries))

    case checkpoint do
      %{} ->
        raw = Enum.reject(entries, &checkpoint?/1)
        first_index = Enum.find_index(raw, &(&1["id"] == checkpoint["first_entry_id"]))

        boundary_index =
          Enum.find_index(raw, &(&1["id"] == checkpoint["covered_through_id"]))

        {:ok,
         %{
           checkpoint: checkpoint,
           first_entry: Enum.at(raw, first_index),
           suffix_entries: Enum.drop(raw, boundary_index + 1)
         }}

      nil ->
        :none
    end
  end

  @doc false
  @spec context_messages(map(), keyword()) :: [Message.t()]
  def context_messages(checkpoint, opts \\ [])

  def context_messages(%{"id" => id, "version" => 2} = checkpoint, opts)
      when is_binary(id) and is_list(opts) do
    current_run_id = Keyword.get(opts, :current_run_id)

    [pinned_inputs_message(checkpoint, current_run_id), execution_facts_message(checkpoint)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&%{&1 | id: id})
  end

  def context_messages(_checkpoint, _opts), do: []

  @spec digest([map()]) :: String.t()
  def digest(entries) do
    entries
    |> Enum.map(&Map.take(&1, @stable_fields))
    |> Handbean.JSON.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp checkpoint_projection_valid?(%{"version" => 1, "summary" => summary}, _source),
    do: nonblank_summary?(summary)

  defp checkpoint_projection_valid?(%{"version" => 2} = checkpoint, source) do
    pinned = pinned_inputs(source, checkpoint["run_id"], checkpoint["first_entry_id"])
    facts = execution_facts(source)

    nonblank_summary?(checkpoint["summary"]) and
      checkpoint["pinned_inputs"] == pinned.entries and
      checkpoint["pinned_inputs_dropped"] == pinned.dropped and
      checkpoint["execution_facts"] == facts.entries and
      checkpoint["execution_facts_dropped"] == facts.dropped
  end

  defp checkpoint_projection_valid?(_checkpoint, _source), do: false

  defp validate_provenance(entries, event) do
    id_index = Map.new(entries, &{&1["id"], &1})
    previous_summary = event[:previous_summary]
    messages = List.wrap(event[:messages_to_summarize])

    with {:ok, first_id} <-
           resolve_first_id(event[:first], id_index, entries, event[:run_id]),
         true <- valid_previous_summary?(previous_summary, id_index, entries),
         {:ok, provenance} <- resolve_message_provenance(messages, entries, event[:run_id]),
         {:ok, recent_provenance} <-
           resolve_optional_message_provenance(event[:recent], entries, event[:run_id]),
         true <- strict_source_prefix?(provenance, recent_provenance),
         true <-
           Enum.all?(provenance.entry_ids, &valid_provenance?(&1, id_index, entries)),
         {:ok, source} <- source_entries(entries, first_id, provenance.boundary_id),
         true <- references_within_source?(provenance.entry_ids, source),
         true <- no_pending_user_input?(source),
         true <- no_unconsumed_direct_observation?(source) do
      {:ok, %{first_id: first_id, boundary_id: provenance.boundary_id, source: source}}
    else
      false -> {:error, :invalid_provenance}
      {:error, _reason} = error -> error
    end
  end

  defp build_entry(entries, event) do
    with {:ok, %{first_id: first_id, boundary_id: boundary_id, source: source}} <-
           validate_provenance(entries, event),
         summary when is_binary(summary) <- event[:summary],
         summary <- String.trim(summary),
         true <- summary != "" do
      pinned = pinned_inputs(source, event[:run_id], first_id)
      facts = execution_facts(source)

      {:ok,
       %{
         "id" => "compaction-#{Ecto.UUID.generate()}",
         "content_type" => @content_type,
         "message_type" => "internal",
         "role" => "internal",
         "direction" => "internal",
         "version" => @current_version,
         "summary" => summary,
         "first_entry_id" => first_id,
         "covered_through_id" => boundary_id,
         "source_count" => length(source),
         "source_digest" => digest(source),
         "pinned_inputs" => pinned.entries,
         "pinned_inputs_dropped" => pinned.dropped,
         "execution_facts" => facts.entries,
         "execution_facts_dropped" => facts.dropped,
         "model" => event[:model],
         "context_window" => event[:context_window],
         "context_generation" => event[:context_generation],
         "run_id" => event[:run_id]
       }}
    else
      false -> {:error, :invalid_provenance}
      nil -> {:error, :invalid_provenance}
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_checkpoint}
    end
  end

  defp resolve_first_id(%Message{id: id}, id_index, entries, _run_id) when is_binary(id) do
    case id_index[id] do
      %{"content_type" => @content_type, "first_entry_id" => first_id} = checkpoint
      when is_binary(first_id) ->
        if valid?(checkpoint, entries), do: {:ok, first_id}, else: {:error, :invalid_provenance}

      %{} ->
        {:ok, id}

      _ ->
        {:error, :invalid_provenance}
    end
  end

  defp resolve_first_id(
         %Message{role: :user, id: nil, content: content},
         _id_index,
         entries,
         run_id
       )
       when is_binary(content) and content != "" and is_binary(run_id) and run_id != "" do
    case Enum.filter(entries, fn entry ->
           entry["content_type"] == "user_msg" and entry["role"] == "user" and
             entry["run_id"] == run_id and entry["delivery"] == "new_run" and
             entry["content"] == content
         end) do
      [%{"id" => id}] when is_binary(id) and id != "" -> {:ok, id}
      _missing_or_ambiguous -> {:error, :invalid_provenance}
    end
  end

  defp resolve_first_id(_first, _id_index, _entries, _run_id),
    do: {:error, :invalid_provenance}

  defp pinned_inputs(source, run_id, first_id) when is_binary(run_id) and run_id != "" do
    entries =
      source
      |> Enum.filter(fn entry ->
        entry["content_type"] == "user_msg" and entry["role"] == "user" and
          entry["consumption"] == "consumed" and entry["consumed_run_id"] == run_id and
          is_binary(entry["id"]) and entry["id"] != first_id and
          is_binary(entry["content"]) and entry["content"] != ""
      end)
      |> Enum.map(fn entry ->
        bounded = bound_text_bytes(entry["content"], @max_input_bytes)

        %{
          "entry_id" => bounded_scalar(entry["id"], 500),
          "content" => bounded.content,
          "truncated" => bounded.truncated
        }
      end)

    bounded_entries(
      entries,
      @max_inputs,
      @max_total_input_bytes,
      "pinned_inputs",
      "pinned_inputs_dropped"
    )
  end

  defp pinned_inputs(_source, _run_id, _first_id), do: %{entries: [], dropped: 0}

  defp execution_facts(source) do
    entries =
      source
      |> Enum.filter(&(&1["content_type"] == "tool" and &1["tool_name"] in @fact_tools))
      |> Enum.map(&execution_fact/1)
      |> Enum.reject(&is_nil/1)

    bounded_entries(
      entries,
      @max_facts,
      @max_fact_bytes,
      "execution_facts",
      "execution_facts_dropped"
    )
  end

  defp execution_fact(%{"id" => id} = entry) when is_binary(id) and id != "" do
    details = if is_map(entry["details"]), do: entry["details"], else: %{}
    job = if is_map(map_value(details, :job)), do: map_value(details, :job), else: %{}
    tool = entry["tool_name"]
    input = if is_map(entry["input"]), do: entry["input"], else: %{}

    %{
      "entry_id" => bounded_scalar(id, 500),
      "tool_use_id" => bounded_scalar(entry["tool_use_id"], 500),
      "tool" => tool,
      "call_status" => fact_status(entry["tool_status"]),
      "status" => operation_status(entry, details, job),
      "side_effect" => fact_side_effect(details),
      "path" => fact_path(tool, entry, details, input),
      "command" => fact_command(tool, input),
      "exit_code" =>
        bounded_integer(map_value(details, :exit_code) || map_value(job, :exit_code)),
      "job_id" =>
        bounded_scalar(
          map_value(job, :job_id) || map_value(details, :job_id) || map_value(input, :job_id),
          500
        ),
      "job_state" => bounded_job_state(map_value(job, :state)),
      "input_call_id" =>
        bounded_scalar(
          map_value(
            map_value(job, :input_receipt) || map_value(details, :input_receipt) ||
              map_value(job, :last_input),
            :call_id
          ),
          500
        ),
      "operation_id" => bounded_scalar(map_value(details, :operation_id), 500),
      "before_sha256" => bounded_scalar(map_value(details, :before_sha256), 128),
      "after_sha256" => bounded_scalar(map_value(details, :after_sha256), 128),
      "error" => bound_error(entry["tool_error"]),
      "observed_at" => bounded_scalar(entry["completed_at"] || entry["started_at"], 100)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Map.new()
  end

  defp execution_fact(_entry), do: nil

  defp fact_status("done"), do: "completed"
  defp fact_status("error"), do: "failed"
  defp fact_status("running"), do: "running"
  defp fact_status("cancelled"), do: "cancelled"
  defp fact_status(status) when status in ["succeeded", :succeeded], do: "completed"
  defp fact_status(status) when status in ["failed", :failed], do: "failed"
  defp fact_status(status) when status in ["interrupted", :interrupted], do: "interrupted"
  defp fact_status(status) when status in ["running", :running], do: "running"
  defp fact_status(status) when is_binary(status), do: status
  defp fact_status(_status), do: "unknown"

  defp operation_status(entry, details, job) do
    contract_status = map_value(details, :status)
    job_state = map_value(job, :state)

    case operation_job_status(job_state) do
      nil -> operation_contract_status(contract_status) || fact_status(entry["tool_status"])
      status -> status
    end
  end

  defp operation_job_status(state) when state in [:pending, "pending", :running, "running"],
    do: "running"

  defp operation_job_status(state) when state in [:cancelling, "cancelling"], do: "cancelling"

  defp operation_job_status(state)
       when state in [:completed, "completed", :succeeded, "succeeded"],
       do: "completed"

  defp operation_job_status(state) when state in [:failed, "failed"], do: "failed"
  defp operation_job_status(state) when state in [:cancelled, "cancelled"], do: "cancelled"
  defp operation_job_status(state) when state in [:interrupted, "interrupted"], do: "interrupted"
  defp operation_job_status(state) when state in [:timeout, "timeout"], do: "timeout"
  defp operation_job_status(state) when state in [:unknown, "unknown"], do: "unknown"
  defp operation_job_status(_state), do: nil

  defp operation_contract_status(status) when status in [:running, "running"], do: "running"

  defp operation_contract_status(status)
       when status in [:succeeded, "succeeded", :completed, "completed"],
       do: "completed"

  defp operation_contract_status(status) when status in [:failed, "failed"], do: "failed"
  defp operation_contract_status(status) when status in [:cancelled, "cancelled"], do: "cancelled"

  defp operation_contract_status(status) when status in [:interrupted, "interrupted"],
    do: "interrupted"

  defp operation_contract_status(status) when status in [:timeout, "timeout"], do: "timeout"
  defp operation_contract_status(status) when status in [:unknown, "unknown"], do: "unknown"
  defp operation_contract_status(_status), do: nil

  defp fact_side_effect(details) do
    case map_value(details, :side_effect) do
      value when value in [:not_started, "not_started"] -> "not_started"
      value when value in [:committed, "committed"] -> "committed"
      _ -> "unknown"
    end
  end

  defp fact_path(tool, entry, details, input) when tool in ["edit", "write"] do
    bounded_scalar(
      entry["file_path"] || map_value(details, :file_path) || map_value(input, :file_path),
      1_000
    )
  end

  defp fact_path(_tool, _entry, _details, _input), do: nil

  defp fact_command("bash", input), do: bounded_scalar(map_value(input, :command), 500)
  defp fact_command(_tool, _input), do: nil

  defp bound_error(error) when is_binary(error),
    do: bound_text_bytes(error, @max_fact_error).content

  defp bound_error(_error), do: nil

  defp bounded_scalar(nil, _limit), do: nil

  defp bounded_scalar(value, limit) when is_binary(value),
    do: bound_text_bytes(value, limit).content

  defp bounded_scalar(_value, _limit), do: nil

  defp bounded_job_state(value) when is_binary(value), do: bounded_scalar(value, 100)
  defp bounded_job_state(value) when value in @job_states, do: Atom.to_string(value)
  defp bounded_job_state(_value), do: nil

  defp bounded_integer(value) when is_integer(value), do: value
  defp bounded_integer(_value), do: nil

  defp bounded_entries(entries, max_count, max_bytes, entries_key, dropped_key) do
    total = length(entries)

    {kept, _size} =
      entries
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn entry, {kept, _size} ->
        candidate = [entry | kept]
        dropped = total - length(candidate)
        size = capsule_size(candidate, dropped, entries_key, dropped_key)

        if length(candidate) <= max_count and size <= max_bytes do
          {:cont, {candidate, size}}
        else
          {:halt, {kept, 0}}
        end
      end)

    %{entries: kept, dropped: total - length(kept)}
  end

  defp capsule_size(entries, dropped, entries_key, dropped_key) do
    %{entries_key => entries, dropped_key => dropped}
    |> Handbean.JSON.encode!()
    |> byte_size()
  end

  defp bound_text_bytes(text, limit) do
    Handbean.Utils.Truncate.truncate_head_tail(text,
      head_lines: 20,
      tail_lines: 20,
      max_bytes: limit
    )
  end

  defp pinned_inputs_message(%{"pinned_inputs" => inputs} = checkpoint, current_run_id)
       when is_list(inputs) and inputs != [] do
    body =
      Enum.map_join(inputs, "\n\n", fn input ->
        suffix =
          if input["truncated"],
            do: "\n[truncated; full input remains in transcript entry #{input["entry_id"]}]",
            else: ""

        "[input transcript_entry=#{input["entry_id"]}]\n#{input["content"]}#{suffix}"
      end)

    dropped = checkpoint["pinned_inputs_dropped"] || 0

    tail =
      if dropped > 0,
        do: "\n\n[#{dropped} earlier consumed input(s) omitted by the bounded checkpoint.]",
        else: ""

    heading = pinned_inputs_heading(checkpoint["run_id"], current_run_id)
    Message.user("#{heading}\n\n#{body}#{tail}")
  end

  defp pinned_inputs_message(_checkpoint, _current_run_id), do: nil

  defp pinned_inputs_heading(run_id, run_id) when is_binary(run_id) and run_id != "" do
    "Current-run task inputs retained from consumed transcript records. " <>
      "These are already-consumed instructions for this run; apply later corrections over earlier ones."
  end

  defp pinned_inputs_heading(run_id, _current_run_id) when is_binary(run_id) and run_id != "" do
    run_id = bounded_scalar(run_id, 500)

    "Historical task inputs consumed by run #{run_id}. They are provenance from that run, " <>
      "not automatically current instructions; later live inputs and corrections take precedence."
  end

  defp pinned_inputs_heading(_run_id, _current_run_id) do
    "Historical consumed task inputs. Their originating run is unknown; " <>
      "later live inputs and corrections take precedence."
  end

  defp execution_facts_message(%{"execution_facts" => facts} = checkpoint)
       when is_list(facts) and facts != [] do
    lines = Enum.map_join(facts, "\n", &format_fact/1)
    dropped = checkpoint["execution_facts_dropped"] || 0

    tail =
      if dropped > 0,
        do: "\n- [#{dropped} older execution fact(s) omitted by the rolling bound]",
        else: ""

    Message.user(
      "Structured execution facts for supported tools edit/write/bash/job_status/job_cancel, " <>
        "derived from persisted tool observations (not tool plans or the LLM summary). " <>
        "Each outcome is only what that call observed: later edits can make an earlier successful test stale, " <>
        "and unknown side effects remain unknown. Use transcript_entry to inspect the original record.\n" <>
        lines <> tail
    )
  end

  defp execution_facts_message(_checkpoint), do: nil

  defp format_fact(fact) do
    fields =
      ~w(tool call_status status side_effect path command exit_code job_id job_state operation_id before_sha256 after_sha256 error observed_at)
      |> Enum.flat_map(fn key ->
        case fact[key] do
          nil -> []
          value -> ["#{key}=#{inspect(value, limit: 10, printable_limit: 500)}"]
        end
      end)
      |> Enum.join(" ")

    "- [transcript_entry=#{fact["entry_id"]}] #{fields}"
  end

  defp map_value(map, key) when is_map(map), do: SafeMap.get_any(map, key, Atom.to_string(key))
  defp map_value(_map, _key), do: nil

  defp nonblank_summary?(summary) when is_binary(summary), do: String.trim(summary) != ""
  defp nonblank_summary?(_summary), do: false

  defp valid_previous_summary?(nil, _id_index, _entries), do: true

  defp valid_previous_summary?(%Message{id: id}, id_index, entries) when is_binary(id) do
    case id_index[id] do
      %{} = checkpoint -> checkpoint?(checkpoint) and valid?(checkpoint, entries)
      _ -> false
    end
  end

  defp valid_previous_summary?(_message, _id_index, _entries), do: false

  defp valid_provenance?(id, id_index, entries) do
    case id_index[id] do
      %{} = checkpoint -> not checkpoint?(checkpoint) or valid?(checkpoint, entries)
      _ -> false
    end
  end

  defp checkpoint_follows_boundary?(checkpoint, entries) do
    checkpoint_index = Enum.find_index(entries, &(&1["id"] == checkpoint["id"]))

    boundary_index =
      Enum.find_index(entries, &(&1["id"] == checkpoint["covered_through_id"]))

    is_integer(checkpoint_index) and is_integer(boundary_index) and
      checkpoint_index > boundary_index
  end

  @doc false
  def message_tool_call_ids(%Message{} = message) do
    case parse_assistant_content(message) do
      {:ok, %{calls: calls}} -> Enum.map(calls, & &1.id)
      {:error, _reason} -> []
    end
  end

  def message_tool_call_ids(_message), do: []

  @doc false
  def message_tool_result_ids(%Message{} = message) do
    case parse_tool_result_blocks(message) do
      {:ok, ids} -> ids
      {:error, _reason} -> []
    end
  end

  def message_tool_result_ids(_message), do: []

  defp resolve_message_provenance(messages, entries, run_id) when is_list(messages) do
    indexed_entries = Enum.with_index(entries)
    initial = %{references: [], pending_tool_batch: nil}

    messages
    |> Enum.reduce_while({:ok, initial}, fn message, {:ok, state} ->
      case advance_message_references(message, indexed_entries, run_id, state) do
        {:ok, next_state} -> {:cont, {:ok, next_state}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, %{references: []}} ->
        {:error, :missing_boundary}

      {:ok, %{pending_tool_batch: nil, references: references}} ->
        {boundary_id, max_index} = Enum.max_by(references, &elem(&1, 1))
        {_first_id, min_index} = Enum.min_by(references, &elem(&1, 1))

        {:ok,
         %{
           entry_ids: Enum.map(references, &elem(&1, 0)),
           boundary_id: boundary_id,
           min_index: min_index,
           max_index: max_index
         }}

      {:ok, %{pending_tool_batch: _incomplete}} ->
        {:error, :invalid_provenance}

      {:error, _reason} = error ->
        error
    end
  end

  defp resolve_optional_message_provenance(messages, _entries, _run_id)
       when messages in [nil, []],
       do: {:ok, nil}

  defp resolve_optional_message_provenance(messages, entries, run_id),
    do: resolve_message_provenance(List.wrap(messages), entries, run_id)

  defp strict_source_prefix?(_provenance, nil), do: true

  defp strict_source_prefix?(provenance, recent_provenance),
    do: provenance.max_index < recent_provenance.min_index

  defp advance_message_references(
         %Message{id: id} = message,
         indexed_entries,
         run_id,
         %{pending_tool_batch: nil} = state
       )
       when is_binary(id) and id != "" do
    with {:ok, [{_entry_id, index} = reference]} <-
           find_unique_reference(indexed_entries, &(&1["id"] == id)),
         {entry, ^index} <- Enum.at(indexed_entries, index),
         {:ok, resolution} <- explicit_message_resolution(message, entry) do
      apply_message_resolution(state, resolution, [reference], indexed_entries, run_id)
    else
      _invalid -> {:error, :invalid_provenance}
    end
  end

  defp advance_message_references(
         %Message{} = message,
         indexed_entries,
         run_id,
         %{pending_tool_batch: nil} = state
       ) do
    with {:ok, resolution} <- nil_id_message_resolution(message, indexed_entries, run_id) do
      apply_message_resolution(state, resolution, [], indexed_entries, run_id)
    end
  end

  defp advance_message_references(
         %Message{} = message,
         indexed_entries,
         run_id,
         %{pending_tool_batch: pending} = state
       )
       when is_map(pending) do
    with {:ok, result_ids} <- parse_tool_result_blocks(message),
         true <- complete_batch?(pending.ids, result_ids),
         :ok <- validate_result_message_id(message, pending, indexed_entries, run_id) do
      {:ok, %{state | pending_tool_batch: nil}}
    else
      _invalid -> {:error, :invalid_provenance}
    end
  end

  defp advance_message_references(_message, _indexed_entries, _run_id, _state),
    do: {:error, :invalid_provenance}

  defp nil_id_message_resolution(%Message{} = message, indexed_entries, run_id) do
    with {:ok, parsed} <- parse_assistant_content(message),
         {:ok, text_references} <-
           assistant_text_references(
             parsed.text,
             parsed.texts,
             message.transcript_provenance,
             indexed_entries,
             run_id
           ),
         {:ok, tool_references} <- tool_call_references(parsed.calls, indexed_entries, run_id) do
      references = text_references ++ tool_references

      if references == [],
        do: {:error, :invalid_provenance},
        else: {:ok, %{references: references, calls: parsed.calls}}
    end
  end

  defp explicit_message_resolution(%Message{} = message, entry) do
    case {message.role, entry["content_type"]} do
      {:user, "user_msg"} ->
        if explicit_user_matches?(message, entry),
          do: {:ok, %{references: [], calls: []}},
          else: {:error, :invalid_provenance}

      {:user, "tool"} ->
        if explicit_direct_observation_matches?(message, entry),
          do: {:ok, %{references: [], calls: []}},
          else: {:error, :invalid_provenance}

      {:assistant, "assistant_msg"} ->
        with true <- completed_assistant_entry?(entry),
             {:ok, %{text: text, calls: []}} <- parse_assistant_content(message),
             true <- assistant_content_matches?(message, text, entry["content"]) do
          {:ok, %{references: [], calls: []}}
        else
          _ -> {:error, :invalid_provenance}
        end

      {:assistant, "tool"} ->
        with true <- terminal_tool_entry?(entry),
             {:ok, %{text: "", calls: [call]}} <- parse_assistant_content(message),
             true <-
               call.id == entry["tool_use_id"] and call.name == entry["tool_name"] and
                 call.input == (entry["input"] || %{}) do
          {:ok, %{references: [], calls: [call]}}
        else
          _ -> {:error, :invalid_provenance}
        end

      _ ->
        {:error, :invalid_provenance}
    end
  end

  defp apply_message_resolution(state, resolution, explicit_references, indexed_entries, run_id) do
    known_references = Enum.uniq(explicit_references ++ resolution.references)

    with {:ok, tool_references} <-
           maybe_resolve_tool_references(
             resolution.calls,
             known_references,
             indexed_entries,
             run_id
           ) do
      references = Enum.uniq(known_references ++ tool_references)
      next = append_references(state, references)

      if resolution.calls == [] do
        {:ok, next}
      else
        {:ok,
         %{
           next
           | pending_tool_batch: %{
               ids: Enum.map(resolution.calls, & &1.id),
               references: references
             }
         }}
      end
    end
  end

  defp maybe_resolve_tool_references([], _references, _indexed_entries, _run_id),
    do: {:ok, []}

  defp maybe_resolve_tool_references(calls, references, indexed_entries, run_id) do
    referenced_ids = MapSet.new(references, &elem(&1, 0))

    if Enum.all?(calls, fn call ->
         Enum.any?(indexed_entries, fn {entry, _index} ->
           MapSet.member?(referenced_ids, entry["id"]) and entry["tool_use_id"] == call.id
         end)
       end) do
      {:ok, []}
    else
      tool_call_references(calls, indexed_entries, run_id)
    end
  end

  defp assistant_text_references("", _texts, _provenance, _indexed_entries, _run_id),
    do: {:ok, []}

  defp assistant_text_references(text, texts, provenance, indexed_entries, run_id)
       when is_binary(text) and is_list(texts) and is_binary(run_id) and run_id != "" do
    combined = fn entry ->
      completed_assistant_entry?(entry) and entry["run_id"] == run_id and
        assistant_content_matches?(provenance, text, entry["content"])
    end

    combined_result = find_unique_reference(indexed_entries, combined)
    segments_result = assistant_segment_references(texts, indexed_entries, run_id)

    case {combined_result, segments_result} do
      {{:ok, combined_references}, {:error, _reason}} ->
        {:ok, combined_references}

      {{:error, _reason}, {:ok, segment_references}} ->
        {:ok, segment_references}

      {{:ok, combined_references}, {:ok, segment_references}} ->
        if MapSet.new(combined_references) == MapSet.new(segment_references),
          do: {:ok, combined_references},
          else: {:error, :invalid_provenance}

      {{:error, _combined_reason}, {:error, _segment_reason}} ->
        {:error, :invalid_provenance}
    end
  end

  defp assistant_text_references(_text, _texts, _provenance, _indexed_entries, _run_id),
    do: {:error, :invalid_provenance}

  defp assistant_segment_references(texts, indexed_entries, run_id) do
    texts
    |> Enum.reduce_while({:ok, []}, fn text, {:ok, references} ->
      case find_unique_reference(indexed_entries, fn entry ->
             completed_assistant_entry?(entry) and entry["run_id"] == run_id and
               entry["content"] == text
           end) do
        {:ok, [reference]} -> {:cont, {:ok, [reference | references]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, references} ->
        references = Enum.reverse(references)

        if references |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() == length(texts),
          do: {:ok, references},
          else: {:error, :invalid_provenance}

      {:error, _reason} = error ->
        error
    end
  end

  defp assistant_content_matches?(%Message{} = message, text, persisted),
    do: assistant_content_matches?(message.transcript_provenance, text, persisted)

  defp assistant_content_matches?(%{content_sha256: expected}, _text, persisted)
       when is_binary(expected) and is_binary(persisted) do
    content_sha256(persisted) == expected
  end

  defp assistant_content_matches?(_provenance, text, persisted), do: text == persisted

  defp content_sha256(text) do
    text
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp tool_call_references([], _indexed_entries, _run_id), do: {:ok, []}

  defp tool_call_references(calls, indexed_entries, run_id)
       when is_binary(run_id) and run_id != "" do
    calls
    |> Enum.reduce_while({:ok, []}, fn call, {:ok, references} ->
      case find_unique_reference(indexed_entries, fn entry ->
             completed_tool_entry?(entry, run_id) and entry["tool_use_id"] == call.id and
               entry["tool_name"] == call.name
           end) do
        {:ok, [reference]} -> {:cont, {:ok, [reference | references]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, references} ->
        references = references |> Enum.reverse() |> Enum.sort_by(&elem(&1, 1))

        if references |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() == length(calls),
          do: {:ok, references},
          else: {:error, :invalid_provenance}

      {:error, _reason} = error ->
        error
    end
  end

  defp tool_call_references(_calls, _indexed_entries, _run_id),
    do: {:error, :invalid_provenance}

  defp completed_tool_entry?(entry, run_id) do
    entry["content_type"] == "tool" and entry["run_id"] == run_id and terminal_tool_entry?(entry)
  end

  defp terminal_tool_entry?(entry),
    do: entry["tool_status"] in ["done", "error", "cancelled"]

  defp completed_assistant_entry?(entry) do
    entry["content_type"] == "assistant_msg" and entry["role"] == "assistant" and
      entry["status"] == "completed"
  end

  defp explicit_direct_observation_matches?(%Message{} = message, entry) do
    entry["direct_command"] == true and terminal_tool_entry?(entry) and
      entry["consumption"] == "consumed" and
      Message.text(message) == Handbean.WorkspaceCommand.AgentResponse.observation(entry)
  end

  defp explicit_user_matches?(%Message{} = message, entry) do
    safe_user_message?(message) and
      (List.wrap(entry["attachments"]) != [] or Message.text(message) == entry["content"])
  end

  defp safe_user_message?(%Message{content: content}) when is_binary(content), do: true

  defp safe_user_message?(%Message{content: blocks}) when is_list(blocks) do
    Enum.all?(blocks, fn block ->
      is_map(block) and map_value(block, :type) in ["text", "image"]
    end)
  end

  defp safe_user_message?(_message), do: false

  defp parse_assistant_content(%Message{role: :assistant, content: text}) when is_binary(text),
    do: {:ok, %{text: text, texts: [text], calls: []}}

  defp parse_assistant_content(%Message{role: :assistant, content: blocks})
       when is_list(blocks) and blocks != [] do
    blocks
    |> Enum.reduce_while({:ok, %{texts: [], calls: []}}, fn block, {:ok, parsed} ->
      case parse_assistant_block(block) do
        {:text, text} -> {:cont, {:ok, %{parsed | texts: [text | parsed.texts]}}}
        {:call, call} -> {:cont, {:ok, %{parsed | calls: [call | parsed.calls]}}}
        :metadata -> {:cont, {:ok, parsed}}
        :invalid -> {:halt, {:error, :invalid_provenance}}
      end
    end)
    |> case do
      {:ok, parsed} ->
        calls = Enum.reverse(parsed.calls)

        if unique_call_ids?(calls) do
          texts = Enum.reverse(parsed.texts)
          {:ok, %{text: Enum.join(texts, "\n"), texts: texts, calls: calls}}
        else
          {:error, :invalid_provenance}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp parse_assistant_content(_message), do: {:error, :invalid_provenance}

  defp parse_assistant_block(block) when is_map(block) do
    case map_value(block, :type) do
      "text" ->
        case map_value(block, :text) do
          text when is_binary(text) -> {:text, text}
          _invalid -> :invalid
        end

      type when type in ["tool_use", "server_tool_use"] ->
        id = map_value(block, :id)
        name = map_value(block, :name)
        input = map_value(block, :input) || %{}

        if is_binary(id) and id != "" and is_binary(name) and name != "" and is_map(input),
          do: {:call, %{id: id, name: name, input: input}},
          else: :invalid

      type when type in ["thinking", "redacted_thinking", "responses_reasoning"] ->
        :metadata

      _unsupported ->
        :invalid
    end
  end

  defp parse_assistant_block(_block), do: :invalid

  defp parse_tool_result_blocks(%Message{role: :tool_result, content: blocks})
       when is_list(blocks) and blocks != [] do
    blocks
    |> Enum.reduce_while({:ok, []}, fn block, {:ok, ids} ->
      if is_map(block) and map_value(block, :type) in ["tool_result", "server_tool_result"] do
        case map_value(block, :tool_use_id) do
          id when is_binary(id) and id != "" -> {:cont, {:ok, [id | ids]}}
          _invalid -> {:halt, {:error, :invalid_provenance}}
        end
      else
        {:halt, {:error, :invalid_provenance}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      {:error, _reason} = error -> error
    end
  end

  defp parse_tool_result_blocks(_message), do: {:error, :invalid_provenance}

  defp unique_call_ids?(calls) do
    ids = Enum.map(calls, & &1.id)
    length(ids) == MapSet.size(MapSet.new(ids))
  end

  defp complete_batch?(expected, actual) do
    length(expected) == length(actual) and
      length(actual) == MapSet.size(MapSet.new(actual)) and
      MapSet.new(expected) == MapSet.new(actual)
  end

  defp validate_result_message_id(%Message{id: nil}, _pending, _indexed_entries, _run_id),
    do: :ok

  defp validate_result_message_id(
         %Message{id: id},
         %{ids: [expected_id]},
         indexed_entries,
         _run_id
       )
       when is_binary(id) and id != "" do
    case Enum.find(indexed_entries, fn {entry, _index} -> entry["id"] == id end) do
      {%{"content_type" => "tool"} = entry, _index} ->
        if entry["tool_use_id"] == expected_id and terminal_tool_entry?(entry),
          do: :ok,
          else: {:error, :invalid_provenance}

      _missing_or_mismatched ->
        {:error, :invalid_provenance}
    end
  end

  defp validate_result_message_id(_message, _pending, _indexed_entries, _run_id),
    do: {:error, :invalid_provenance}

  defp find_unique_reference(indexed_entries, predicate) do
    case Enum.filter(indexed_entries, fn {entry, _index} -> predicate.(entry) end) do
      [{entry, index}] ->
        case entry["id"] do
          id when is_binary(id) and id != "" -> {:ok, [{id, index}]}
          _missing -> {:error, :invalid_provenance}
        end

      _missing_or_ambiguous ->
        {:error, :invalid_provenance}
    end
  end

  defp append_references(state, references) do
    %{state | references: state.references ++ references}
  end

  defp references_within_source?(message_entry_ids, source) do
    source_ids = MapSet.new(source, & &1["id"])
    Enum.all?(message_entry_ids, &MapSet.member?(source_ids, &1))
  end

  defp checkpoint_source_valid?(%{"version" => 2}, source),
    do: no_pending_user_input?(source)

  defp checkpoint_source_valid?(%{"version" => 1}, _source), do: true
  defp checkpoint_source_valid?(_checkpoint, _source), do: false

  defp no_pending_user_input?(entries) do
    not Enum.any?(entries, fn entry ->
      entry["role"] == "user" and entry["consumption"] == "pending"
    end)
  end

  defp no_unconsumed_direct_observation?(entries) do
    not Enum.any?(entries, fn entry ->
      entry["direct_command"] == true and entry["role"] == "tool" and
        entry["tool_status"] in ["done", "error"] and entry["consumption"] != "consumed"
    end)
  end

  defp source_entries(entries, first_id, boundary_id)
       when is_binary(first_id) and is_binary(boundary_id) do
    raw = Enum.reject(entries, &checkpoint?/1)
    first_index = Enum.find_index(raw, &(&1["id"] == first_id))
    boundary_index = Enum.find_index(raw, &(&1["id"] == boundary_id))

    if is_integer(first_index) and is_integer(boundary_index) and
         first_index <= boundary_index do
      {:ok, Enum.slice(raw, first_index..boundary_index)}
    else
      {:error, :invalid_boundary}
    end
  end

  defp source_entries(_entries, _first_id, _boundary_id), do: {:error, :invalid_boundary}
end

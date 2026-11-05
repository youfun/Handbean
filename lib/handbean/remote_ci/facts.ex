defmodule Handbean.RemoteCI.Facts do
  @moduledoc false

  import Ecto.Query

  alias Handbean.ConversationTranscriptStore
  alias Handbean.Repo
  alias Handbean.Storage.{Conversation, ConversationEntry}

  @content_type "remote_ci_fact"
  @version 1
  @default_page_size 50
  @max_page_size 100
  @max_conversation_facts 200
  @max_conversation_waits 100

  def content_type, do: @content_type

  def append_registered(conversation_id, wait) do
    append(conversation_id, "registered", wait.wait_id, %{
      "workspace_id" => wait.workspace_id,
      "registering_run_id" => wait.registering_run_id,
      "registering_tool_call_id" => wait.registering_tool_call_id,
      "repository_id" => wait.repository_id,
      "repository" => wait.repository,
      "workflow_id" => wait.workflow_id,
      "run_id" => wait.run_id,
      "run_attempt" => wait.run_attempt,
      "head_sha" => wait.head_sha,
      "instruction" => wait.instruction,
      "continuation_version" => 1
    })
  end

  def append_cancelled(conversation_id, wait_id) do
    append(conversation_id, "cancelled", wait_id, %{})
  end

  def append_result(conversation_id, wait_id, result) do
    append(conversation_id, "result_received", wait_id, %{
      "delivery_id" => result.delivery_id,
      "repository_id" => result.repository_id,
      "repository" => result.repository,
      "workflow_id" => result.workflow_id,
      "run_id" => result.run_id,
      "run_attempt" => result.run_attempt,
      "head_sha" => result.head_sha,
      "conclusion" => result.conclusion,
      "url" => result.url
    })
  end

  def list(conversation_id) when is_binary(conversation_id) do
    entries =
      ConversationEntry
      |> where(
        [entry],
        entry.conversation_id == ^conversation_id and entry.content_type == @content_type
      )
      |> order_by([entry], asc: entry.sequence)
      |> limit(^(@max_conversation_facts + 1))
      |> Repo.all()

    if length(entries) > @max_conversation_facts do
      {:error, :too_many_remote_ci_facts}
    else
      {:ok, entries |> Enum.map(&selected_fact/1) |> Enum.reject(&is_nil/1)}
    end
  end

  def waits(conversation_id) when is_binary(conversation_id) do
    registrations =
      registration_query()
      |> where([entry], entry.conversation_id == ^conversation_id)
      |> order_by([entry], asc: entry.id)
      |> limit(^(@max_conversation_waits + 1))
      |> Repo.all()

    if length(registrations) > @max_conversation_waits do
      {:error, :too_many_remote_ci_waits}
    else
      waits =
        Enum.flat_map(registrations, fn registration ->
          wait_id = get_in(registration.payload, ["remote_ci", "wait_id"])

          case wait_id do
            wait_id when is_binary(wait_id) ->
              case wait(conversation_id, wait_id) do
                {:ok, wait} -> [wait]
                {:error, _reason} -> []
              end

            _ ->
              []
          end
        end)

      {:ok, waits}
    end
  end

  def wait(conversation_id, wait_id) when is_binary(conversation_id) and is_binary(wait_id) do
    registration_id = fact_id("registered", wait_id, %{})

    case fact_entry(conversation_id, registration_id) do
      nil ->
        {:error, :not_found}

      registration ->
        terminal = first_terminal(conversation_id, wait_id)

        case fold(Enum.reject([registration, terminal], &is_nil/1)) do
          [wait] -> {:ok, wait}
          _ -> {:error, :not_found}
        end
    end
  end

  def find_wait_by_identity(conversation_id, identity)
      when is_binary(conversation_id) and is_map(identity) do
    query =
      registration_query()
      |> where([entry], entry.conversation_id == ^conversation_id)
      |> where_identity(identity)
      |> order_by([entry], asc: entry.id)
      |> limit(1)

    case Repo.one(query) do
      %ConversationEntry{payload: %{"remote_ci" => %{"wait_id" => wait_id}}}
      when is_binary(wait_id) ->
        wait(conversation_id, wait_id)

      _ ->
        :error
    end
  end

  def matching_open_wait_page(result, opts \\ []) when is_map(result) do
    with {:ok, limit} <- page_limit(opts) do
      after_id = Keyword.get(opts, :after_id, 0)

      rows =
        registration_query()
        |> join(:inner, [entry], conversation in Conversation,
          on: conversation.id == entry.conversation_id
        )
        |> where(
          [entry, conversation],
          conversation.status == "active" and conversation.scope == "workspace" and
            conversation.visibility == "user" and is_nil(conversation.archived_at)
        )
        |> where(
          [entry, conversation],
          fragment(
            "json_extract(?, '$.remote_ci.workspace_id') = ?",
            entry.payload,
            conversation.workspace_id
          )
        )
        |> where_identity(result)
        |> where([entry], entry.id > ^after_id)
        |> where(
          [entry],
          fragment(
            "NOT EXISTS (SELECT 1 FROM conversation_entries AS terminal WHERE terminal.conversation_id = ? AND terminal.content_type = 'remote_ci_fact' AND json_extract(terminal.payload, '$.remote_ci.wait_id') = json_extract(?, '$.remote_ci.wait_id') AND json_extract(terminal.payload, '$.remote_ci.kind') IN ('cancelled', 'result_received'))",
            entry.conversation_id,
            entry.payload
          )
        )
        |> order_by([entry], asc: entry.id)
        |> limit(^(limit + 1))
        |> Repo.all()

      page(rows, limit, fn entry ->
        entry
        |> selected_fact()
        |> then(&fold([&1]))
        |> List.first()
      end)
    end
  end

  def result_high_watermark do
    result_query()
    |> select([entry], max(entry.id))
    |> Repo.one()
  end

  def result_page(after_id, through_id, opts \\ [])
      when is_integer(after_id) and is_integer(through_id) do
    with {:ok, limit} <- page_limit(opts) do
      query =
        result_query()
        |> where([entry], entry.id > ^after_id and entry.id <= ^through_id)
        |> maybe_filter_conversation(Keyword.get(opts, :conversation_id))
        |> order_by([entry], asc: entry.id)
        |> limit(^(limit + 1))

      rows = Repo.all(query)
      selected = Enum.take(rows, limit)
      waits = waits_for_results(selected)
      cursor = selected |> List.last() |> row_id(after_id)

      {:ok, %{items: waits, cursor: cursor, has_more?: length(rows) > limit}}
    end
  end

  def fold(entries) when is_list(entries) do
    entries
    |> Enum.sort_by(& &1["sequence"])
    |> Enum.reduce(%{}, &fold_fact/2)
    |> Map.values()
    |> Enum.sort_by(& &1.registered_sequence)
  end

  def identity(wait) do
    {
      wait.repository_id,
      wait.repository,
      wait.workflow_id,
      wait.run_id,
      wait.run_attempt,
      wait.head_sha
    }
  end

  def matches_result?(wait, result) do
    identity(wait) ==
      {
        result.repository_id,
        result.repository,
        result.workflow_id,
        result.run_id,
        result.run_attempt,
        result.head_sha
      }
  end

  def remote_ci_fact?(entry) when is_map(entry), do: entry["content_type"] == @content_type
  def remote_ci_fact?(_entry), do: false

  defp registration_query do
    from entry in ConversationEntry,
      where:
        entry.content_type == @content_type and
          fragment("json_extract(?, '$.remote_ci.kind') = 'registered'", entry.payload)
  end

  defp result_query do
    from entry in ConversationEntry,
      where:
        entry.content_type == @content_type and
          fragment("json_extract(?, '$.remote_ci.kind') = 'result_received'", entry.payload)
  end

  defp where_identity(query, identity) do
    query
    |> where(
      [entry],
      fragment(
        "json_extract(?, '$.remote_ci.repository_id') = ?",
        entry.payload,
        ^identity.repository_id
      )
    )
    |> where(
      [entry],
      fragment(
        "json_extract(?, '$.remote_ci.repository') = ?",
        entry.payload,
        ^identity.repository
      )
    )
    |> where(
      [entry],
      fragment(
        "json_extract(?, '$.remote_ci.workflow_id') = ?",
        entry.payload,
        ^identity.workflow_id
      )
    )
    |> where(
      [entry],
      fragment("json_extract(?, '$.remote_ci.run_id') = ?", entry.payload, ^identity.run_id)
    )
    |> where(
      [entry],
      fragment(
        "json_extract(?, '$.remote_ci.run_attempt') = ?",
        entry.payload,
        ^identity.run_attempt
      )
    )
    |> where(
      [entry],
      fragment("json_extract(?, '$.remote_ci.head_sha') = ?", entry.payload, ^identity.head_sha)
    )
  end

  defp maybe_filter_conversation(query, conversation_id) when is_binary(conversation_id),
    do: where(query, [entry], entry.conversation_id == ^conversation_id)

  defp maybe_filter_conversation(query, _conversation_id), do: query

  defp page(rows, limit, mapper) do
    selected = Enum.take(rows, limit)
    items = selected |> Enum.map(mapper) |> Enum.reject(&is_nil/1)
    cursor = selected |> List.last() |> row_id(0)
    {:ok, %{items: items, cursor: cursor, has_more?: length(rows) > limit}}
  end

  defp waits_for_results(result_rows) do
    registrations =
      result_rows
      |> Enum.map(fn entry ->
        wait_id = get_in(entry.payload, ["remote_ci", "wait_id"])
        {entry.conversation_id, fact_id("registered", wait_id, %{})}
      end)
      |> registration_lookup_query()
      |> Repo.all()
      |> Map.new(fn entry -> {{entry.conversation_id, entry.entry_id}, selected_fact(entry)} end)

    Enum.flat_map(result_rows, fn result_row ->
      result = selected_fact(result_row)
      wait_id = get_in(result, ["remote_ci", "wait_id"])
      registration_id = fact_id("registered", wait_id, %{})

      case Map.get(registrations, {result_row.conversation_id, registration_id}) do
        nil ->
          []

        registration ->
          case fold([registration, result]) do
            [wait] -> [%{cursor: result_row.id, wait: wait}]
            _ -> []
          end
      end
    end)
  end

  @doc false
  def registration_lookup_query([]), do: where(ConversationEntry, [entry], false)

  def registration_lookup_query([{conversation_id, entry_id} | rest]) do
    first =
      dynamic(
        [entry],
        entry.conversation_id == ^conversation_id and entry.entry_id == ^entry_id
      )

    predicate =
      Enum.reduce(rest, first, fn {conversation_id, entry_id}, predicate ->
        dynamic(
          [entry],
          ^predicate or
            (entry.conversation_id == ^conversation_id and entry.entry_id == ^entry_id)
        )
      end)

    from entry in ConversationEntry, where: ^predicate
  end

  defp first_terminal(conversation_id, wait_id) do
    ConversationEntry
    |> where(
      [entry],
      entry.conversation_id == ^conversation_id and entry.content_type == @content_type
    )
    |> where(
      [entry],
      fragment("json_extract(?, '$.remote_ci.wait_id') = ?", entry.payload, ^wait_id)
    )
    |> where(
      [entry],
      fragment(
        "json_extract(?, '$.remote_ci.kind') IN ('cancelled', 'result_received')",
        entry.payload
      )
    )
    |> order_by([entry], asc: entry.sequence)
    |> limit(1)
    |> Repo.one()
    |> selected_fact()
  end

  defp fact_entry(conversation_id, entry_id) do
    ConversationEntry
    |> where(
      [entry],
      entry.conversation_id == ^conversation_id and entry.entry_id == ^entry_id
    )
    |> Repo.one()
    |> selected_fact()
  end

  defp append(conversation_id, kind, wait_id, fields) do
    fact =
      fields
      |> Map.merge(%{
        "version" => @version,
        "kind" => kind,
        "wait_id" => wait_id
      })

    entry = %{
      "id" => fact_id(kind, wait_id, fields),
      "content_type" => @content_type,
      "message_type" => "remote_ci",
      "role" => "system",
      "direction" => "internal",
      "status" => "final",
      "content" => "",
      "remote_ci" => fact
    }

    case ConversationTranscriptStore.append(conversation_id, entry) do
      {:ok, persisted} -> {:ok, persisted}
      {:error, :duplicate_id} -> equivalent_existing(conversation_id, entry)
      error -> error
    end
  end

  defp equivalent_existing(conversation_id, entry) do
    case fact_entry(conversation_id, entry["id"]) do
      %{"remote_ci" => remote_ci} = existing ->
        if remote_ci == entry["remote_ci"],
          do: {:ok, existing},
          else: {:error, :fact_conflict}

      _ ->
        {:error, :fact_conflict}
    end
  end

  defp fact_id("registered", wait_id, _fields), do: "remote-ci-wait-#{wait_id}"
  defp fact_id("cancelled", wait_id, _fields), do: "remote-ci-cancel-#{wait_id}"

  defp fact_id("result_received", wait_id, fields) do
    digest = digest({fields["run_id"], fields["run_attempt"]})
    "remote-ci-result-#{wait_id}-#{digest}"
  end

  defp fold_fact(%{"remote_ci" => %{"version" => @version} = fact} = entry, waits) do
    wait_id = fact["wait_id"]

    case fact["kind"] do
      "registered" -> put_registration(waits, wait_id, fact, entry)
      "cancelled" -> put_terminal(waits, wait_id, :cancelled, fact, entry)
      "result_received" -> put_terminal(waits, wait_id, :result_received, fact, entry)
      _ -> waits
    end
  end

  defp fold_fact(_entry, waits), do: waits

  defp put_registration(waits, wait_id, fact, entry) do
    if Map.has_key?(waits, wait_id) do
      waits
    else
      wait = %{
        wait_id: wait_id,
        conversation_id: entry["conversation_id"],
        workspace_id: fact["workspace_id"],
        registering_run_id: fact["registering_run_id"],
        registering_tool_call_id: fact["registering_tool_call_id"],
        repository_id: fact["repository_id"],
        repository: fact["repository"],
        workflow_id: fact["workflow_id"],
        run_id: fact["run_id"],
        run_attempt: fact["run_attempt"],
        head_sha: fact["head_sha"],
        instruction: fact["instruction"],
        continuation_version: fact["continuation_version"],
        registered_sequence: entry["sequence"],
        terminal: nil,
        terminal_sequence: nil,
        result: nil
      }

      Map.put(waits, wait_id, wait)
    end
  end

  defp put_terminal(waits, wait_id, terminal, fact, entry) do
    case Map.get(waits, wait_id) do
      %{terminal: nil} = wait ->
        result = if terminal == :result_received, do: fact

        Map.put(waits, wait_id, %{
          wait
          | terminal: terminal,
            terminal_sequence: entry["sequence"],
            result: result
        })

      _ ->
        waits
    end
  end

  defp selected_fact(nil), do: nil

  defp selected_fact(%ConversationEntry{payload: %{"remote_ci" => fact}} = entry)
       when is_map(fact) do
    %{
      "conversation_id" => entry.conversation_id,
      "sequence" => entry.sequence,
      "remote_ci" => fact,
      "id" => entry.entry_id,
      "content_type" => entry.content_type
    }
  end

  defp selected_fact(_entry), do: nil

  defp row_id(nil, default), do: default
  defp row_id(%ConversationEntry{id: id}, _default), do: id

  defp page_limit(opts) do
    case Keyword.get(opts, :limit, @default_page_size) do
      limit when is_integer(limit) and limit > 0 and limit <= @max_page_size -> {:ok, limit}
      _ -> {:error, :invalid_limit}
    end
  end

  defp digest(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end
end

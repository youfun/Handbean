defmodule Handbean.Agent.Advisor do
  @moduledoc """
  Advisor resolution, consult budget, and review gate decisions.

  The module owns request construction and verdict validation. `Turn` calls
  one gate entry and does not infer a pass from free text.
  """

  alias Handbean.Agent.ModelConfig

  @modes ~w(off consult review plan_review)a
  @blocker_kinds ~w(goal_questionable human_decision missing_evidence)a
  @repair_limit 2
  @consult_timeout_ms 300_000
  @review_timeout_ms 300_000
  @run_budget_ms 8 * 60 * 1000
  @readonly ~w(read grep file_search code_search list_artifacts read_artifact)
  @max_goal_excerpt_chars 4_000

  def modes, do: @modes
  def blocker_kinds, do: @blocker_kinds
  def repair_limit, do: @repair_limit
  def consult_timeout_ms, do: @consult_timeout_ms
  def review_timeout_ms, do: @review_timeout_ms
  def run_budget_ms, do: @run_budget_ms
  def readonly_tools, do: @readonly

  def initial_state(mode \\ :off) do
    %{
      mode: normalize_mode(mode),
      phase: :executing,
      consults: 0,
      repairs: 0,
      spent_ms: 0,
      criteria_version: 1,
      criteria: [],
      goal_artifact_id: nil,
      goal_slug: nil,
      goal_title: nil,
      goal_content: nil,
      goal_last_edited_by: nil,
      contract_error: nil,
      blocker_kind: nil,
      blocker_question: nil,
      request_id: nil,
      artifact_digest: nil,
      verdict: nil,
      autonomous?: false
    }
  end

  def normalize_mode(mode) when mode in @modes, do: mode
  def normalize_mode("off"), do: :off
  def normalize_mode("consult"), do: :consult
  def normalize_mode("review"), do: :review
  def normalize_mode("plan_review"), do: :plan_review
  def normalize_mode(nil), do: :off
  def normalize_mode(_), do: {:error, :invalid_advisor_mode}

  @doc """
  Resolve the advisor for a run. A configured model can be called. A missing
  or disabled advisor does not block the run and does not expose the tool.
  There is no per-run task mode.
  """
  def validate_start(workspace_path, opts) when is_list(opts) do
    case resolve(workspace_path) do
      {:ok, resolved} ->
        {:ok, for_model(resolved, Keyword.get(opts, :model), Keyword.get(opts, :provider_config))}

      _ ->
        {:ok, unavailable()}
    end
  end

  def resolve(workspace_path) do
    case Handbean.Settings.advisor_resolution(workspace_path) do
      {:ok, %{model: model, reasoning: reasoning, source: source}} ->
        case ModelConfig.resolve_model_for_workspace(workspace_path, model) do
          {:ok, _config, model_id} ->
            [provider_id, _] = String.split(model, "/", parts: 2)

            {:ok,
             %{
               composite_id: model,
               provider_id: provider_id,
               model_id: model_id,
               reasoning: reasoning,
               source: source
             }}

          {:error, reason} ->
            {:error, reason}
        end

      other ->
        other
    end
  end

  def review?(%{mode: mode}), do: mode in [:review, :plan_review]
  def review?(mode), do: mode in [:review, :plan_review]

  @doc "Derive availability without losing the configured advisor target."
  def for_model(%{provider_id: provider, model_id: model} = pin, parent_model, provider_config)
      when is_binary(provider) and is_binary(model) do
    same? = same_model?(%{provider_id: provider, model_id: model}, parent_model, provider_config)

    pin
    |> Map.put(:available, not same?)
    |> Map.put(:reason, if(same?, do: :same_model, else: nil))
  end

  def for_model(pin, _parent_model, _provider_config), do: pin

  @doc "Compare resolved catalog provider and model identifiers, independent of reasoning."
  def same_model?(%{provider_id: provider, model_id: model}, parent_model, provider_config)
      when is_binary(provider) and provider != "" and is_binary(model) and model != "" and
             is_map(provider_config) do
    provider == (provider_config[:provider_key] || provider_config["provider_key"]) and
      model == parent_model
  end

  def same_model?(_, _, _), do: false

  def same_resolved_model?(model, provider_config, parent_model, parent_provider_config)
      when is_map(provider_config) do
    same_model?(
      %{
        provider_id: provider_config[:provider_key] || provider_config["provider_key"],
        model_id: model
      },
      parent_model,
      parent_provider_config
    )
  end

  def same_resolved_model?(_, _, _, _), do: false

  def tool_visible?(%{available: false}), do: false
  def tool_visible?(%{composite_id: id}) when is_binary(id) and id != "", do: true
  def tool_visible?(_), do: false

  def charge(state, ms) when is_integer(ms) and ms >= 0 do
    %{state | spent_ms: state.spent_ms + ms}
  end

  def record_consult(state), do: %{state | consults: state.consults + 1}

  def stale?(state, digest, request_id) do
    state.artifact_digest != digest or state.request_id != request_id
  end

  def stale?(state, digest, request_id, criteria_version) do
    stale?(state, digest, request_id) or
      Map.get(state, :criteria_version, 1) != criteria_version
  end

  @doc """
  Synchronize the advisor's durable goal and checklist criteria from `Handbean.Artifacts`.
  """
  def sync_state(%Handbean.Agent.State{} = state, opts \\ []) when is_list(opts) do
    conv_id = conversation_id(state, opts)
    %{state | advisor: sync_criteria(state.advisor, conv_id)}
  end

  def sync_criteria(advisor, conversation_id)
      when is_map(advisor) and is_binary(conversation_id) and conversation_id != "" do
    case safe_acceptance_contract(conversation_id) do
      {:ok,
       %{
         artifact_id: artifact_id,
         slug: slug,
         title: title,
         revision: revision,
         last_edited_by: last_edited_by,
         content: content,
         criteria: criteria
       }} ->
        Map.merge(advisor, %{
          criteria: criteria,
          criteria_version: revision,
          goal_artifact_id: artifact_id,
          goal_slug: slug,
          goal_title: title,
          goal_content: content,
          goal_last_edited_by: last_edited_by,
          contract_error: nil
        })

      {:ok, nil} ->
        if Map.get(advisor, :goal_artifact_id) != nil do
          Map.merge(advisor, %{
            criteria: [],
            criteria_version: 1,
            goal_artifact_id: nil,
            goal_slug: nil,
            goal_title: nil,
            goal_content: nil,
            goal_last_edited_by: nil,
            contract_error: nil
          })
        else
          Map.put(advisor, :contract_error, nil)
        end

      {:error, reason} ->
        Map.put(advisor, :contract_error, reason)

      other ->
        Map.put(advisor, :contract_error, other)
    end
  end

  def sync_criteria(advisor, _conversation_id) when is_map(advisor),
    do: Map.put(advisor, :contract_error, nil)

  def validate_verdict(payload, expected_criteria \\ [])

  def validate_verdict(%{"verdict" => verdict} = payload, expected_criteria)
      when verdict in ["pass", "revise", "blocked"] and is_list(expected_criteria) do
    findings = Map.get(payload, "findings", [])
    notes = Map.get(payload, "notes", [])
    criteria = Map.get(payload, "criteria", [])

    with true <-
           (is_list(findings) and is_list(notes) and is_list(criteria) and
              Enum.all?(criteria, &is_map/1)) ||
             {:error, :invalid_verdict},
         {:ok, blocker_kind} <- parse_blocker_kind(payload),
         {:ok, question} <- optional_string(payload, "question"),
         {:ok, reason} <- optional_string(payload, "reason") do
      cond do
        verdict == "pass" and findings != [] ->
          {:error, :pass_with_findings}

        verdict == "pass" and not is_nil(blocker_kind) ->
          {:error, :pass_with_blocker}

        verdict == "pass" and not criteria_satisfied?(criteria, expected_criteria) ->
          {:error, :pass_with_unmet_criteria}

        verdict == "revise" and findings == [] and
            blocker_kind not in [:goal_questionable, :human_decision] ->
          {:error, :revise_without_findings}

        true ->
          {:ok,
           %{
             verdict: String.to_existing_atom(verdict),
             findings: findings,
             notes: notes,
             criteria: criteria,
             blocker_kind: blocker_kind,
             question: question,
             reason: reason
           }}
      end
    end
  end

  def validate_verdict(_, _), do: {:error, :invalid_verdict}

  @doc """
  Decide the gate after a review call, before the queue is sealed.

  A pass is usable only when the request id and artifact digest still match.
  """
  def gate(state, verdict, digest, request_id) do
    blocker_kind = Map.get(verdict, :blocker_kind)
    question = Map.get(verdict, :question)

    cond do
      state.spent_ms >= @run_budget_ms ->
        {:blocked, %{state | phase: :reviewing, verdict: :blocked}}

      not is_nil(Map.get(state, :contract_error)) ->
        {:blocked, %{state | phase: :reviewing, verdict: :blocked}}

      stale?(state, digest, request_id) ->
        {:stale, %{state | request_id: nil, verdict: nil}}

      verdict.verdict == :pass and
          not criteria_satisfied?(Map.get(verdict, :criteria, []), Map.get(state, :criteria, [])) ->
        {:blocked, %{state | phase: :reviewing, verdict: :blocked}}

      verdict.verdict == :pass ->
        {:pass,
         %{
           state
           | phase: :reviewing,
             verdict: :pass,
             request_id: request_id,
             blocker_kind: nil,
             blocker_question: nil
         }}

      verdict.verdict == :blocked or blocker_kind in [:goal_questionable, :human_decision] ->
        {:blocked,
         %{
           state
           | phase: :reviewing,
             verdict: :blocked,
             blocker_kind: blocker_kind,
             blocker_question: question
         }}

      state.repairs >= @repair_limit ->
        {:blocked,
         %{
           state
           | phase: :reviewing,
             verdict: :blocked,
             blocker_kind: blocker_kind,
             blocker_question: question
         }}

      true ->
        {:revise,
         %{
           state
           | phase: :repairing,
             verdict: :revise,
             repairs: state.repairs + 1,
             request_id: nil,
             blocker_kind: nil,
             blocker_question: nil
         }}
    end
  end

  @doc "Pin used when a run has no workspace advisor."
  def unavailable, do: unavailable_pin()

  defp unavailable_pin do
    %{
      available: false,
      composite_id: nil,
      provider_id: nil,
      model_id: nil,
      reasoning: nil,
      source: nil
    }
  end

  @doc """
  Run one acceptance review through Delegation and validate its verdict.

  A missing runner, invalid JSON, or exhausted budget is `blocked`, never `pass`.
  """
  def review(%Handbean.Agent.State{} = state, opts, request_id, digest)
      when is_binary(request_id) do
    state = sync_state(state, opts)
    advisor = state.advisor

    cond do
      advisor.spent_ms >= @run_budget_ms ->
        {:blocked, %{advisor | verdict: :blocked}, "advisor time budget exhausted"}

      not is_nil(Map.get(advisor, :contract_error)) ->
        {:blocked, %{advisor | verdict: :blocked},
         "acceptance contract unavailable: #{inspect(advisor.contract_error)}"}

      not is_pid(state.config.runner_pid) ->
        {:blocked, %{advisor | verdict: :blocked}, "advisor review requires an active run"}

      true ->
        started = System.monotonic_time(:millisecond)

        result =
          Handbean.Agent.Delegation.run(
            %{"prompt" => review_prompt(state, digest)},
            review_context(state, opts, request_id),
            :advisor
          )

        advisor = charge(advisor, System.monotonic_time(:millisecond) - started)
        conv_id = conversation_id(state, opts)

        case contract_status(advisor, conv_id) do
          :ok ->
            interpret(advisor, result, digest, request_id)

          :stale ->
            refreshed = sync_criteria(advisor, conv_id)

            if is_nil(Map.get(refreshed, :contract_error)) do
              {:stale, %{refreshed | request_id: nil, verdict: nil}}
            else
              {:blocked, %{refreshed | verdict: :blocked},
               "acceptance contract unavailable: #{inspect(refreshed.contract_error)}"}
            end

          {:error, reason} ->
            {:blocked, %{advisor | verdict: :blocked, contract_error: reason},
             "acceptance contract unavailable: #{inspect(reason)}"}
        end
    end
  end

  defp review_context(state, opts, request_id) do
    config = state.config

    %{
      delegation_config: config,
      runner_pid: config.runner_pid,
      run_id: config.run_id,
      conversation_id: conversation_id(state, opts),
      working_directory: config.working_directory,
      workspace_id: config.context[:workspace_id],
      tool_timeout: config.tool_timeout,
      authorized_tools: review_authorized_tools(config),
      advisor_request_id: request_id,
      advisor_kind: :review,
      profile: :advisor
    }
  end

  defp review_authorized_tools(config) do
    case Handbean.Agent.Tool.Executor.authorized_tools(config) do
      [] -> config.allowed_tools || @readonly
      tools -> tools
    end
  end

  @doc """
  The advisor's own text inside a Delegation result.

  `Delegation.run/3` wraps that text in an outer JSON report. Callers must
  not parse the wrapper.
  """
  def child_text({_status, _wrapper, data}) when is_map(data) do
    case Handbean.Utils.SafeMap.get_any(data, :report, "report") do
      text when is_binary(text) and text != "" -> text
      _ -> nil
    end
  end

  def child_text(_), do: nil

  def review_prompt(state, digest) do
    goal_section = format_goal_section(state.advisor)
    criteria = format_criteria(state.advisor.criteria)

    files =
      Enum.map_join(state.progress.digest.files, "\n", fn {path, hashes} ->
        "- #{path} (#{length(hashes)} versions)"
      end)

    """
    Latest user request:
    #{latest_user_text(state)}
    #{goal_section}
    Criteria (version #{Map.get(state.advisor, :criteria_version, 1)}):
    #{criteria}

    Files touched:
    #{if files == "", do: "(none recorded)", else: files}

    Artifact digest: #{digest}
    Return only JSON: {"verdict":"pass"|"revise"|"blocked","criteria":[{"id":"C1","pass":true,"evidence":"path:line"}],"findings":[{"criterion_id":"C1","evidence":"path:line","impact":"...","fix":"..."}],"blocker_kind":"goal_questionable"|"human_decision"|"missing_evidence","question":"...","reason":"...","notes":[]}
    """
  end

  defp latest_user_text(state) do
    state.messages
    |> Enum.reverse()
    |> Enum.find_value("(no user request)", fn message ->
      if message.role == :user do
        text = Handbean.Agent.Message.text(message)
        if text == "", do: nil, else: text
      end
    end)
  end

  defp interpret(advisor, {:ok, _text, _data} = result, digest, request_id) do
    body = child_text(result) || ""
    expected_criteria = Map.get(advisor, :criteria, [])

    case body |> extract_json() |> validate_verdict(expected_criteria) do
      {:ok, verdict} ->
        case gate(
               %{advisor | artifact_digest: digest, request_id: request_id},
               verdict,
               digest,
               request_id
             ) do
          {:pass, advisor} -> {:pass, advisor}
          {:revise, advisor} -> {:revise, advisor, format_findings(verdict)}
          {:blocked, advisor} -> {:blocked, advisor, format_blocked(verdict)}
          {:stale, advisor} -> {:stale, advisor}
        end

      {:error, reason} ->
        {:blocked, %{advisor | verdict: :blocked}, "invalid advisor verdict: #{inspect(reason)}"}
    end
  end

  defp interpret(advisor, {:error, reason, _data}, _digest, _request_id) do
    {:blocked, %{advisor | verdict: :blocked}, inspect(reason)}
  end

  defp interpret(advisor, {:error, reason}, _digest, _request_id) do
    {:blocked, %{advisor | verdict: :blocked}, inspect(reason)}
  end

  defp interpret(advisor, other, _digest, _request_id) do
    {:blocked, %{advisor | verdict: :blocked}, inspect(other)}
  end

  defp extract_json(text) when is_binary(text) do
    case Regex.run(~r/\{.*\}/s, text) do
      [json] ->
        case Handbean.JSON.decode(json) do
          {:ok, map} when is_map(map) -> map
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  def format_findings(%{findings: findings}) when is_list(findings) do
    text =
      Enum.map_join(findings, "\n", fn finding ->
        id = finding["criterion_id"] || finding["id"] || finding[:criterion_id] || finding[:id]
        impact = finding["impact"] || finding["fix"] || finding[:impact] || finding[:fix]
        "未通过 #{id}: #{impact}"
      end)

    if text == "", do: "验收未通过", else: text
  end

  def format_blocked(verdict) when is_map(verdict) do
    detail =
      non_empty_text(Map.get(verdict, :question)) ||
        non_empty_text(Map.get(verdict, :reason)) ||
        non_empty_findings(Map.get(verdict, :findings, [])) ||
        "验收未通过"

    case Map.get(verdict, :blocker_kind) do
      :goal_questionable -> "目标需校准: #{detail}"
      :human_decision -> "需人工确认: #{detail}"
      _ -> detail
    end
  end

  defp non_empty_findings(findings) when is_list(findings) and findings != [] do
    case format_findings(%{findings: findings}) do
      "验收未通过" -> nil
      text -> text
    end
  end

  defp non_empty_findings(_), do: nil

  defp non_empty_text(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty_text(_), do: nil

  defp parse_blocker_kind(payload) when is_map(payload) do
    cond do
      Map.get(payload, "goal_questionable") == true or
          Map.get(payload, "goalItselfQuestionable") == true ->
        {:ok, :goal_questionable}

      is_nil(Map.get(payload, "blocker_kind")) ->
        {:ok, nil}

      Map.get(payload, "blocker_kind") == "goal_questionable" ->
        {:ok, :goal_questionable}

      Map.get(payload, "blocker_kind") == "human_decision" ->
        {:ok, :human_decision}

      Map.get(payload, "blocker_kind") == "missing_evidence" ->
        {:ok, :missing_evidence}

      true ->
        {:error, :invalid_blocker_kind}
    end
  end

  defp optional_string(payload, key) do
    case Map.get(payload, key) do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, non_empty_text(value)}
      _ -> {:error, :invalid_verdict}
    end
  end

  defp criteria_satisfied?(criteria, expected_criteria)
       when is_list(criteria) and is_list(expected_criteria) do
    expected_ids = expected_criterion_ids(expected_criteria)

    Enum.all?(criteria, &criterion_satisfied?/1) and
      (expected_ids == [] or
         (criteria != [] and
            MapSet.subset?(
              MapSet.new(expected_ids),
              MapSet.new(Enum.map(criteria, &criterion_id/1))
            )))
  end

  defp criteria_satisfied?(_, _), do: false

  defp criterion_satisfied?(item) when is_map(item) do
    not is_nil(criterion_id(item)) and
      criterion_pass(item) == true and
      not is_nil(criterion_evidence(item))
  end

  defp criterion_satisfied?(_), do: false

  defp criterion_id(item) when is_map(item) do
    non_empty_text(item["id"] || item[:id] || item["criterion_id"] || item[:criterion_id])
  end

  defp criterion_pass(item) when is_map(item) do
    cond do
      Map.has_key?(item, "pass") -> item["pass"]
      Map.has_key?(item, :pass) -> item[:pass]
      Map.has_key?(item, "met") -> item["met"]
      Map.has_key?(item, :met) -> item[:met]
      true -> nil
    end
  end

  defp criterion_evidence(item) when is_map(item) do
    non_empty_text(item["evidence"] || item[:evidence])
  end

  defp expected_criterion_ids(expected_criteria) when is_list(expected_criteria) do
    expected_criteria
    |> Enum.with_index(1)
    |> Enum.map(fn
      {%{id: id}, _idx} when is_binary(id) and id != "" -> id
      {%{"id" => id}, _idx} when is_binary(id) and id != "" -> id
      {_other, idx} -> "C#{idx}"
    end)
  end

  defp format_goal_section(advisor) when is_map(advisor) do
    case Map.get(advisor, :goal_slug) do
      slug when is_binary(slug) and slug != "" ->
        title = Map.get(advisor, :goal_title) || slug
        revision = Map.get(advisor, :criteria_version, 1)
        author = Map.get(advisor, :goal_last_edited_by) || "unknown"
        excerpt = truncate_goal_content(Map.get(advisor, :goal_content))

        "\nSession goal artifact (#{slug}, rev #{revision}, last_edited_by #{author} — #{title}):\n#{excerpt}\n"

      _ ->
        ""
    end
  end

  defp truncate_goal_content(content) when is_binary(content) do
    trimmed = String.trim(content)

    if String.length(trimmed) > @max_goal_excerpt_chars do
      String.slice(trimmed, 0, @max_goal_excerpt_chars) <> "\n...(truncated)"
    else
      trimmed
    end
  end

  defp truncate_goal_content(_), do: ""

  defp format_criteria([]),
    do: "No separate checklist. Judge whether the latest user request is done."

  defp format_criteria(list) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn
      {%{id: id, text: text} = item, _idx} ->
        mark = if Map.get(item, :checked, false), do: "[x]", else: "[ ]"
        line = Map.get(item, :line)
        loc = if is_integer(line), do: " (line #{line})", else: ""
        "- #{mark} #{id}#{loc}: #{text}"

      {text, idx} when is_binary(text) ->
        "- C#{idx}: #{text}"

      {other, idx} ->
        "- C#{idx}: #{inspect(other)}"
    end)
  end

  defp conversation_id(%Handbean.Agent.State{} = state, opts) do
    opts[:conversation_id] || opts[:session_id] ||
      get_in(state.config.context || %{}, [:conversation_id])
  end

  defp contract_status(advisor, conv_id)
       when is_map(advisor) and is_binary(conv_id) and conv_id != "" do
    case safe_acceptance_contract(conv_id) do
      {:ok, %{artifact_id: id, revision: rev}} ->
        if Map.get(advisor, :goal_artifact_id) != id or
             Map.get(advisor, :criteria_version, 1) != rev do
          :stale
        else
          :ok
        end

      {:ok, nil} ->
        if Map.get(advisor, :goal_artifact_id) != nil, do: :stale, else: :ok

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  end

  defp contract_status(_advisor, _conv_id), do: :ok

  defp safe_acceptance_contract(conversation_id) do
    Handbean.Artifacts.acceptance_contract(conversation_id)
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end
end

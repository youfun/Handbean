defmodule Handbean.Evaluation.Runner do
  @moduledoc """
  Runs paired current/candidate evaluations through Handbean's production
  compactor and Coordinator paths.

  The caller must provide an isolated, migrated Handbean data directory. This
  module never resolves or persists provider credentials in an artifact.
  """

  alias Handbean.Agent.{Compactor, Config, Coordinator, Message, ProviderGateway, State}
  alias Handbean.Evaluation.{Probes, ProviderCapture}
  alias Handbean.PubSub.{AgentEvent, Session}

  @trajectory_limit 50
  @max_trajectory_pages 20
  @judge_evidence_bytes 60_000

  @spec run(map()) :: {:ok, map()} | {:error, term()}
  def run(options) when is_map(options) do
    started_at = now()

    runs =
      for repetition <- 1..options.repetitions,
          evaluation_case <- options.cases,
          arm <- ["current", "candidate"] do
        run_one(evaluation_case, arm, repetition, options)
      end

    artifact = %{
      schema_version: 1,
      instrument: "handbean-current-candidate-eval",
      claim:
        "Observed paired outcomes only; this report does not establish statistical non-inferiority.",
      started_at: started_at,
      completed_at: now(),
      source: source_identity(),
      corpus: %{path: options.case_path, sha256: file_hash(options.case_path)},
      candidate: candidate_identity(options),
      model: public_model_identity(options.model),
      reasoning_semantics: %{
        agent: "requested reasoning is passed to the production Coordinator path",
        summary:
          "production compaction may override/remove reasoning and thinking; inspect each provider request's effective_request_config"
      },
      judge_model: public_judge_identity(options[:judge]),
      judge_budget: %{
        timeout_ms: options.budget.timeout_ms,
        max_evidence_bytes_per_target: @judge_evidence_bytes
      },
      scope: %{
        summary_cases:
          "evaluate the production summary strategy seam only; they do not claim durable checkpoint restoration",
        agent_cases:
          "evaluate candidate agent.system through Coordinator; they do not claim candidate.summary was used during agent compaction"
      },
      budget: options.budget,
      repetitions: options.repetitions,
      data_root: Path.relative_to(options.data_root, File.cwd!()),
      runs: runs,
      comparisons: Probes.compare(runs)
    }

    {:ok, artifact}
  end

  @spec rejudge(map(), map() | nil) :: {:ok, map()}
  def rejudge(artifact, judge) when is_map(artifact) do
    canonical = canonical_artifact(artifact)
    timeout_ms = get_in(canonical, ["budget", "timeout_ms"]) || 180_000
    judge_fun = judge_fun(judge, timeout_ms)
    rejudged_at = now()

    runs =
      Enum.map(canonical["runs"] || [], fn run ->
        evidence = run["evidence"] || %{}
        definitions = probe_definitions(run["probes"] || [])

        run
        |> Map.put("evidence_sha256", evidence_hash(evidence))
        |> Map.put(
          "probes",
          Probes.score(evidence, definitions, judge_fun,
            semantic_evidence_limit: @judge_evidence_bytes
          )
        )
      end)

    history_entry = %{
      "rejudged_at" => rejudged_at,
      "previous_judge_model" => canonical["judge_model"],
      "judge_model" => public_judge_identity(judge)
    }

    updated =
      canonical
      |> Map.put("rejudged_at", rejudged_at)
      |> Map.put("rejudge_history", (canonical["rejudge_history"] || []) ++ [history_entry])
      |> Map.put("judge_model", public_judge_identity(judge))
      |> Map.put("runs", runs)
      |> Map.put("comparisons", Probes.compare(runs))

    {:ok, updated}
  end

  defp run_one(evaluation_case, arm, repetition, options) do
    started = System.monotonic_time(:millisecond)
    drain_provider_captures(nil)

    try do
      run_options = isolated_run_options(evaluation_case, arm, repetition, options)

      {result, captures} =
        case evaluation_case.kind do
          :summary ->
            run_summary_with_timeout(evaluation_case, arm, run_options)

          :agent ->
            result = run_agent(evaluation_case, arm, run_options)
            {result, drain_provider_captures(run_options.evaluation_run_key)}
        end

      duration_ms = System.monotonic_time(:millisecond) - started

      case result do
        {:ok, outcome} ->
          evidence =
            outcome.evidence
            |> ProviderCapture.redact(options.model.provider_config)
            |> string_keyed()

          probe_definitions =
            ProviderCapture.redact(evaluation_case.probes, options.model.provider_config)

          probes =
            Probes.score(
              evidence,
              probe_definitions,
              judge_fun(options[:judge], options.budget.timeout_ms),
              semantic_evidence_limit: @judge_evidence_bytes
            )

          %{
            case_id: evaluation_case.id,
            description: evaluation_case.description,
            kind: evaluation_case.kind,
            arm: arm,
            repetition: repetition,
            task_status: "completed",
            task_error: nil,
            duration_ms: duration_ms,
            usage: aggregate_usage(captures),
            provider_calls: captures,
            request_refs: provider_request_refs(captures),
            trajectory_ref: outcome[:trajectory_ref],
            evidence: evidence,
            evidence_sha256: evidence_hash(evidence),
            probes: probes
          }

        {:error, reason, partial} ->
          %{
            case_id: evaluation_case.id,
            description: evaluation_case.description,
            kind: evaluation_case.kind,
            arm: arm,
            repetition: repetition,
            task_status: "failed",
            task_error: redact_error(reason, options.model.provider_config),
            duration_ms: duration_ms,
            usage: aggregate_usage(captures),
            provider_calls: captures,
            request_refs: provider_request_refs(captures),
            trajectory_ref: partial[:trajectory_ref],
            evidence:
              partial[:evidence]
              |> Kernel.||(%{})
              |> ProviderCapture.redact(options.model.provider_config)
              |> string_keyed(),
            probes: []
          }
      end
    rescue
      error ->
        captures = drain_provider_captures(nil)

        %{
          case_id: evaluation_case.id,
          description: evaluation_case.description,
          kind: evaluation_case.kind,
          arm: arm,
          repetition: repetition,
          task_status: "failed",
          task_error: redact_error({error, __STACKTRACE__}, options.model.provider_config),
          duration_ms: System.monotonic_time(:millisecond) - started,
          usage: aggregate_usage(captures),
          provider_calls: captures,
          request_refs: provider_request_refs(captures),
          trajectory_ref: nil,
          evidence: %{},
          probes: []
        }
    end
  end

  defp run_summary_with_timeout(evaluation_case, arm, options) do
    options = Map.put(options, :capture_pid, self())

    task =
      Task.Supervisor.async_nolink(Handbean.AgentRunTaskSupervisor, fn ->
        run_summary(evaluation_case, arm, options)
      end)

    result =
      case Task.yield(task, options.budget.timeout_ms) do
        {:ok, result} ->
          result

        {:exit, reason} ->
          {:error, {:summary_task_exit, reason}, %{evidence: %{}}}

        nil ->
          _ = Task.shutdown(task, :brutal_kill)
          {:error, :summary_timeout, %{evidence: %{}}}
      end

    {result, drain_provider_captures(options.evaluation_run_key)}
  end

  defp run_summary(evaluation_case, arm, options) do
    provider_config =
      capture_config(
        options.model.provider_config,
        options.model.provider,
        options.evaluation_run_key,
        options.capture_pid
      )

    config =
      Config.from_opts(
        provider: ProviderCapture,
        provider_config: provider_config,
        model: options.model.model_id,
        max_tokens: options.budget.context_window,
        compaction: %{keep_recent_tokens: 1, reserve_tokens: 1},
        builtin_memory_enabled: false,
        skills: false,
        working_directory: options.workspace_root
      )

    [first_round | later_rounds] = evaluation_case.rounds
    state = State.init(config, Enum.map(first_round, &message/1))
    prompt_options = summary_prompt_options(arm, options.candidate)

    with {:ok, _state, summaries} <- compact_rounds(state, later_rounds, prompt_options),
         summary when is_binary(summary) <- List.last(summaries) do
      evidence = %{
        summary: summary,
        assistant: "",
        trajectory: "",
        workspace: workspace_evidence(options.workspace_root, evaluation_case.evidence_files)
      }

      {:ok,
       %{
         evidence: evidence,
         trajectory_ref: nil
       }}
    else
      nil -> {:error, :summary_missing, %{evidence: %{}, request_refs: []}}
      {:error, reason} -> {:error, reason, %{evidence: %{}, request_refs: []}}
    end
  end

  defp compact_rounds(state, rounds, prompt_options) do
    with {:ok, compacted, first_summary} <- compact_once(state, prompt_options) do
      Enum.reduce_while(rounds, {:ok, compacted, [first_summary]}, fn round,
                                                                      {:ok, current, summaries} ->
        appended = State.append_messages(current, Enum.map(round, &message/1))

        case compact_once(appended, prompt_options) do
          {:ok, next, summary} -> {:cont, {:ok, next, summaries ++ [summary]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp compact_once(state, prompt_options) do
    round_ref = make_ref()
    owner = self()

    callback = fn event, _state ->
      send(owner, {:evaluation_compaction_complete, round_ref, event.summary})
      :ok
    end

    state = %{state | config: %{state.config | on_compaction_complete: callback}}
    compacted = Compactor.force_compact(state, prompt_options)

    receive do
      {:evaluation_compaction_complete, ^round_ref, summary} when is_binary(summary) ->
        {:ok, compacted, summary}
    after
      0 -> {:error, :summary_compaction_failed}
    end
  end

  defp run_agent(evaluation_case, arm, options) do
    {:ok, conversation} =
      Handbean.ConversationStore.create(options.workspace["id"],
        title: "Evaluation #{evaluation_case.id} #{arm}",
        permission_mode: :yolo
      )

    conversation_id = conversation["id"]

    :ok = Session.subscribe(conversation_id)

    try do
      run_agent_conversation(conversation_id, evaluation_case, arm, options)
    after
      cancel_run(conversation_id)
      :ok = Session.unsubscribe(conversation_id)
    end
  end

  defp run_agent_conversation(conversation_id, evaluation_case, arm, options) do
    run_id = Ecto.UUID.generate()
    evaluation_owner = self()

    provider_config =
      capture_config(
        options.model.provider_config,
        options.model.provider,
        options.evaluation_run_key,
        self()
      )

    run_options =
      [
        workspace_path: options.workspace_root,
        working_directory: options.workspace_root,
        workspace_id: options.workspace["id"],
        provider: ProviderCapture,
        provider_config: provider_config,
        model: options.model.model_id,
        reasoning_level: options.model.reasoning,
        tools: tool_modules(evaluation_case.tools),
        allowed_tools: evaluation_case.tools,
        source: :evaluation,
        streaming: true,
        max_turns: options.budget.max_turns,
        max_tokens: options.budget.context_window,
        timeout_ms: options.budget.timeout_ms,
        run_deadline: System.monotonic_time(:millisecond) + options.budget.timeout_ms,
        run_id: run_id,
        builtin_memory_enabled: false,
        skills: false
      ]
      |> maybe_put_agent_prompt(agent_prompt(arm, options.candidate))
      |> maybe_put_steer_callback(evaluation_case.steer, evaluation_owner, run_id)

    with {:ok, ack} <- Coordinator.start_run(conversation_id, evaluation_case.prompt, run_options),
         :ok <- maybe_steer(conversation_id, ack.run_id, evaluation_case.steer),
         {:ok, terminal} <-
           await_terminal(conversation_id, ack.run_id, options.budget.timeout_ms),
         {:ok, trajectory} <- trajectory(conversation_id, ack.run_id),
         {:ok, transcript} <- Handbean.ConversationTranscriptStore.list(conversation_id) do
      evidence = %{
        summary: "",
        assistant: final_assistant(transcript),
        trajectory: trajectory_evidence(trajectory),
        workspace: workspace_evidence(options.workspace_root, evaluation_case.evidence_files)
      }

      trajectory_ref = %{
        conversation_id: conversation_id,
        run_id: ack.run_id,
        snapshot_version: trajectory.snapshot_version,
        terminal_status: value(terminal, :status),
        isolated_database: Path.relative_to(Handbean.Repo.database_path(), File.cwd!())
      }

      if value(terminal, :status) in [:completed, "completed"] do
        {:ok, %{evidence: evidence, trajectory_ref: trajectory_ref}}
      else
        {:error, {:run_ended, terminal}, %{evidence: evidence, trajectory_ref: trajectory_ref}}
      end
    else
      {:error, reason} ->
        partial = agent_partial(conversation_id, run_id, evaluation_case, options.workspace_root)
        {:error, reason, partial}
    end
  end

  defp isolated_run_options(evaluation_case, arm, repetition, options) do
    run_root =
      Path.join(options.workspace_root, "#{evaluation_case.id}-run#{repetition}-#{arm}")

    File.mkdir_p!(run_root)

    workspace =
      case evaluation_case.kind do
        :agent ->
          case Handbean.WorkspaceStore.add(run_root,
                 name: "Evaluation #{evaluation_case.id} #{arm}"
               ) do
            {:ok, workspace} ->
              workspace

            {:error, reason} ->
              raise "cannot create isolated evaluation workspace: #{inspect(reason)}"
          end

        :summary ->
          nil
      end

    effective_model = %{
      options.model
      | provider_config:
          Map.put(options.model.provider_config, :max_tokens, options.budget.max_output_tokens)
    }

    options
    |> Map.put(:workspace_root, run_root)
    |> Map.put(:workspace, workspace)
    |> Map.put(:model, effective_model)
    |> Map.put(:evaluation_run_key, Ecto.UUID.generate())
  end

  defp agent_partial(conversation_id, run_id, evaluation_case, workspace_root) do
    trajectory_ref = %{conversation_id: conversation_id, run_id: run_id}

    trajectory_text =
      case trajectory(conversation_id, run_id) do
        {:ok, snapshot} -> Handbean.JSON.encode!(Handbean.Log.Redactor.redact(snapshot))
        _ -> ""
      end

    %{
      trajectory_ref: trajectory_ref,
      evidence: %{
        summary: "",
        assistant: "",
        trajectory: trajectory_text,
        workspace: workspace_evidence(workspace_root, evaluation_case.evidence_files)
      }
    }
  end

  defp maybe_steer(_conversation_id, _run_id, nil), do: :ok

  defp maybe_steer(conversation_id, run_id, _text) do
    receive do
      {:evaluation_run_ready, ^run_id, runner, text} ->
        result =
          case Coordinator.enqueue_candidate(conversation_id, text,
                 deliver_as: :steer,
                 expected_run_id: run_id,
                 persist_candidate?: true
               ) do
            {:ok, _ack} -> :ok
            {:error, reason} -> {:error, {:steer_failed, reason}}
          end

        send(runner, {:evaluation_steer_enqueued, run_id})
        result
    after
      5_000 -> {:error, :steer_readiness_timeout}
    end
  end

  defp maybe_put_steer_callback(options, nil, _owner, _run_id), do: options

  defp maybe_put_steer_callback(options, text, owner, run_id) do
    callback = fn
      {:run_start, _payload} ->
        send(owner, {:evaluation_run_ready, run_id, self(), text})

        receive do
          {:evaluation_steer_enqueued, ^run_id} -> :ok
        after
          5_000 -> :ok
        end

      _event ->
        :ok
    end

    Keyword.put(options, :on_event, callback)
  end

  defp await_terminal(conversation_id, run_id, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_terminal(conversation_id, run_id, deadline)
  end

  defp do_await_terminal(conversation_id, run_id, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:agent_event, event} ->
        if terminal_event?(event, run_id) do
          {:ok, value(event, :payload)}
        else
          do_await_terminal(conversation_id, run_id, deadline)
        end
    after
      remaining ->
        _ = Coordinator.cancel(conversation_id)
        {:error, :run_timeout}
    end
  end

  defp terminal_event?(event, run_id) do
    payload = value(event, :payload) || %{}
    status = value(payload, :status)

    value(event, :kind) in [:run_end, "run_end"] and
      value(payload, :run_id) == run_id and
      AgentEvent.terminal_status?(status)
  end

  defp trajectory(conversation_id, run_id) do
    opts = [
      run_id: run_id,
      turn_number: nil,
      kinds: [],
      errors_only: false,
      limit: @trajectory_limit,
      after_sequence: 0,
      snapshot_version: nil
    ]

    with {:ok, first} <- Handbean.ConversationStore.trajectory_snapshot(conversation_id, opts) do
      collect_trajectory_pages(conversation_id, opts, first, 1)
    end
  end

  defp collect_trajectory_pages(_conversation_id, _opts, snapshot, page)
       when not snapshot.entries_have_more? or page >= @max_trajectory_pages do
    {:ok, snapshot}
  end

  defp collect_trajectory_pages(conversation_id, opts, snapshot, page) do
    after_sequence = snapshot.entries |> List.last() |> value(:sequence)

    next_opts =
      opts
      |> Keyword.put(:after_sequence, after_sequence)
      |> Keyword.put(:snapshot_version, snapshot.snapshot_version)

    case Handbean.ConversationStore.trajectory_snapshot(conversation_id, next_opts) do
      {:ok, next} ->
        merged = %{
          snapshot
          | entries: snapshot.entries ++ next.entries,
            entries_have_more?: next.entries_have_more?
        }

        collect_trajectory_pages(conversation_id, next_opts, merged, page + 1)

      {:error, reason} ->
        {:error, {:trajectory_page_failed, reason}}
    end
  end

  defp trajectory_evidence(trajectory) do
    encoded = trajectory |> Handbean.Log.Redactor.redact() |> Handbean.JSON.encode!()

    if trajectory.entries_have_more? or trajectory.runs_truncated? or trajectory.turns_truncated? do
      encoded <> "\n[evidence incomplete: trajectory snapshot truncated]"
    else
      encoded
    end
  end

  defp final_assistant(transcript) do
    transcript
    |> Enum.filter(&(&1["role"] == "assistant" and is_binary(&1["content"])))
    |> List.last()
    |> case do
      %{"content" => content} -> content
      _ -> ""
    end
  end

  defp workspace_evidence(root, paths) do
    evidence =
      Map.new(paths, fn path ->
        absolute = Path.join(root, path)
        {path, read_workspace_evidence(absolute, root)}
      end)

    encoded = Handbean.JSON.encode!(evidence)

    if Enum.any?(evidence, fn {_path, item} -> item[:complete] == false end) do
      encoded <> "\n[evidence incomplete: workspace evidence unavailable]"
    else
      encoded
    end
  end

  defp read_workspace_evidence(absolute, root) do
    with :ok <- Handbean.Security.PathValidator.validate_within_workspace(absolute, root),
         {:ok, %{type: :regular}} <- File.stat(absolute),
         {:ok, content} <-
           File.open(absolute, [:read, :binary], fn file ->
             case IO.binread(file, 20_001) do
               :eof -> ""
               content -> content
             end
           end) do
      if byte_size(content) <= 20_000 do
        %{status: "present", complete: true, content: String.replace_invalid(content)}
      else
        prefix = content |> binary_part(0, 20_000) |> String.replace_invalid("")

        %{
          status: "present",
          complete: false,
          content: prefix <> "[evidence incomplete: workspace file truncated]"
        }
      end
    else
      {:error, :enoent} -> %{status: "absent", complete: true}
      {:ok, %{type: type}} -> %{status: "error", complete: false, error: "not_regular:#{type}"}
      {:error, reason} -> %{status: "error", complete: false, error: redact_error(reason)}
    end
  end

  defp summary_prompt_options("current", _candidate), do: []

  defp summary_prompt_options("candidate", candidate) do
    [
      summary_system_prompt: get_in(candidate, ["summary", "system"]),
      summary_prompt: get_in(candidate, ["summary", "user"])
    ]
  end

  defp agent_prompt("current", _candidate),
    do: Config.default_system_prompt(builtin_memory_enabled: false)

  defp agent_prompt("candidate", candidate), do: get_in(candidate, ["agent", "system"])

  defp maybe_put_agent_prompt(options, nil), do: options
  defp maybe_put_agent_prompt(options, prompt), do: Keyword.put(options, :system_prompt, prompt)

  defp message(%{role: :user, content: content}), do: Message.user(content)
  defp message(%{role: :assistant, content: content}), do: Message.assistant(content)

  defp tool_modules(names) do
    Enum.map(names, fn
      "read" -> Handbean.Tool.Builtin.Read
      "bash" -> Handbean.Tool.Builtin.Bash
    end)
  end

  defp capture_config(provider_config, provider, run_key, capture_pid) do
    provider_config
    |> Map.put(:evaluation_provider, provider)
    |> Map.put(:evaluation_capture_pid, capture_pid)
    |> Map.put(:evaluation_run_key, run_key)
  end

  defp drain_provider_captures(run_key, acc \\ []) do
    receive do
      {:evaluation_provider_request, capture_key, request} ->
        next =
          if is_nil(run_key) or run_key == capture_key,
            do: [%{kind: "request", value: request} | acc],
            else: acc

        drain_provider_captures(run_key, next)

      {:evaluation_provider_response, capture_key, response} ->
        next =
          if is_nil(run_key) or run_key == capture_key,
            do: [%{kind: "response", value: response} | acc],
            else: acc

        drain_provider_captures(run_key, next)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp provider_request_refs(captures) do
    captures
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {%{kind: "request", value: request}, index} ->
        encoded = Handbean.JSON.encode!(request)

        [
          %{
            sequence: index,
            sha256: hash(encoded),
            message_count: length(request.messages),
            tool_names: request.tool_names
          }
        ]

      _other ->
        []
    end)
  end

  defp aggregate_usage(captures) do
    request_count = Enum.count(captures, &(&1.kind == "request"))
    all_responses = Enum.filter(captures, &(&1.kind == "response"))
    successful = Enum.filter(all_responses, &(&1.value.status == :ok))

    incomplete? =
      successful == [] or length(all_responses) != request_count or
        Enum.any?(all_responses, &(&1.value.status != :ok))

    Enum.reduce(
      successful,
      %{input_tokens: 0, output_tokens: 0, unknown: incomplete?},
      fn capture, acc ->
        usage = capture.value.usage || %{}
        input = value(usage, :input_tokens)
        output = value(usage, :output_tokens)

        %{
          input_tokens: acc.input_tokens + if(is_integer(input), do: input, else: 0),
          output_tokens: acc.output_tokens + if(is_integer(output), do: output, else: 0),
          unknown: acc.unknown or not is_integer(input) or not is_integer(output)
        }
      end
    )
  end

  defp judge_fun(nil, _timeout_ms), do: nil

  defp judge_fun(judge, timeout_ms) do
    fn evidence, probes -> timed_judge(evidence, probes, judge, timeout_ms) end
  end

  defp timed_judge(evidence, probes, judge_config, timeout_ms) do
    task =
      Task.Supervisor.async_nolink(Handbean.AgentRunTaskSupervisor, fn ->
        judge(evidence, probes, judge_config)
      end)

    case Task.yield(task, timeout_ms) do
      {:ok, result} ->
        ProviderCapture.redact(result, judge_config.provider_config)

      {:exit, reason} ->
        {:error, ProviderCapture.redact({:judge_task_exit, reason}, judge_config.provider_config)}

      nil ->
        _ = Task.shutdown(task, :brutal_kill)
        {:error, :judge_timeout}
    end
  end

  defp judge(evidence, probes, judge) do
    statements =
      Enum.map(probes, fn probe ->
        %{id: probe.id, statement: probe.text, evidence_target: probe.target}
      end)

    evidence =
      Map.new(evidence, fn {target, text} -> {target, bounded(text, @judge_evidence_bytes)} end)

    prompt =
      Handbean.JSON.encode!(%{statements: statements, evidence: evidence}, pretty: true)

    messages = [
      Message.user(
        "Judge each statement only against the supplied evidence. Return a JSON array with " <>
          "one object per statement: {\"id\": string, \"verdict\": \"present\"|\"absent\", " <>
          "\"quote\": short exact evidence}. Do not use outside knowledge.\n\n" <> prompt
      )
    ]

    config =
      judge.provider_config
      |> Map.put(:model, judge.model_id)
      |> Map.put(:stream, false)
      |> Map.put(:use_previous_response_id, false)
      |> Map.put(:system_prompt, "You are a strict evidence judge. Output JSON only.")

    with {:ok, response} <- ProviderGateway.complete(judge.provider, messages, [], config),
         {:ok, text} <- response_text(response),
         {:ok, decoded} <- Handbean.JSON.decode(extract_json(text)),
         true <- is_list(decoded) do
      {:ok, decoded}
    else
      false -> {:error, :judge_not_array}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_judge_result, other}}
    end
  end

  defp response_text(%{messages: messages}) when is_list(messages) do
    text = messages |> Enum.map(&Message.text/1) |> Enum.filter(&is_binary/1) |> Enum.join("\n")
    if text == "", do: {:error, :empty_judge_response}, else: {:ok, text}
  end

  defp response_text(_response), do: {:error, :invalid_judge_response}

  defp extract_json(text) do
    text = String.trim(text)

    case Regex.run(~r/```(?:json)?\s*(.*?)\s*```/s, text, capture: :all_but_first) do
      [json] -> json
      _ -> text
    end
  end

  defp probe_definitions(probes) do
    Enum.map(probes, fn probe ->
      %{
        id: value(probe, :id),
        kind: value(probe, :kind),
        target: value(probe, :target),
        text: value(probe, :text),
        expect: value(probe, :expect)
      }
    end)
  end

  defp candidate_identity(options) do
    %{
      path: options.candidate_path,
      version: options.candidate["version"],
      sha256: file_hash(options.candidate_path),
      summary_prompt_sha256: prompt_hash(options.candidate["summary"]),
      agent_prompt_sha256: prompt_hash(options.candidate["agent"]),
      current_agent_base_prompt_sha256:
        prompt_hash(Config.default_system_prompt(builtin_memory_enabled: false)),
      agent_prompt_boundary:
        "both arms use an explicit controlled base prompt and identical production Config appenders; project AGENTS/workspace context is intentionally excluded",
      current_summary_prompt_sha256: prompt_hash(Compactor.summary_prompts())
    }
  end

  defp public_model_identity(model) do
    %{
      composite_id: model.composite_id,
      provider: model.provider_id,
      model: model.model_id,
      api: model.provider_config[:api],
      reasoning: model.reasoning
    }
  end

  defp public_judge_identity(nil), do: nil
  defp public_judge_identity(judge), do: public_model_identity(judge)

  defp source_identity do
    {revision, _status} = System.cmd("git", ["rev-parse", "HEAD"], stderr_to_stdout: true)
    {changes, dirty_status} = System.cmd("git", ["status", "--porcelain"])

    %{
      revision: String.trim(revision),
      dirty: dirty_status == 0 and String.trim(changes) != "",
      compactor_module_md5: module_md5(Compactor)
    }
  end

  defp module_md5(module) do
    module.module_info(:md5) |> Base.encode16(case: :lower)
  end

  defp prompt_hash(nil), do: nil
  defp prompt_hash(value), do: value |> Handbean.JSON.encode!() |> hash()

  defp file_hash(path) do
    case File.read(path) do
      {:ok, body} -> hash(body)
      {:error, _reason} -> nil
    end
  end

  defp evidence_hash(evidence), do: evidence |> Handbean.JSON.encode!() |> hash()

  defp hash(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp cancel_run(conversation_id) do
    _ = Coordinator.cancel(conversation_id)
    _ = Handbean.AgentRunSupervisor.stop_run(conversation_id)
    :ok
  end

  defp redact_error(reason), do: redact_error(reason, %{})

  defp redact_error({error, stacktrace}, provider_config)
       when is_exception(error) and is_list(stacktrace) do
    :error
    |> Exception.format(error, stacktrace)
    |> ProviderCapture.redact(provider_config)
  end

  defp redact_error(reason, provider_config) do
    reason
    |> inspect(limit: 50, printable_limit: 2_000)
    |> ProviderCapture.redact(provider_config)
  end

  defp bounded(value, max_bytes) when is_binary(value) and byte_size(value) > max_bytes do
    value
    |> binary_part(0, max_bytes)
    |> String.replace_invalid("")
    |> Kernel.<>("[truncated]")
  end

  defp bounded(value, _max_bytes) when is_binary(value), do: value
  defp bounded(_value, _max_bytes), do: ""

  defp canonical_artifact(artifact) do
    artifact
    |> Handbean.Log.Redactor.redact()
    |> Handbean.JSON.encode!()
    |> Handbean.JSON.decode!()
  end

  defp string_keyed(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond) |> DateTime.to_iso8601()
end

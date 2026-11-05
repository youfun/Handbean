defmodule Handbean.Evaluation.RunnerTest do
  use ExUnit.Case, async: true

  alias Handbean.Agent.Message
  alias Handbean.Evaluation.{Artifact, Runner}

  defmodule SummaryProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, _tools, config) do
      marker =
        if config.system_prompt == "candidate summary system",
          do: "CANDIDATE-OK",
          else: "CURRENT-OK"

      {:ok,
       %{
         stop_reason: :end_turn,
         messages: [Message.assistant(marker)],
         usage: %{input_tokens: 11, output_tokens: 3},
         response_metadata: %{id: marker}
       }}
    end

    @impl true
    def stream(messages, tools, config, _on_chunk), do: complete(messages, tools, config)
  end

  defmodule HangingProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, _tools, _config) do
      receive do
        :never -> {:error, :unexpected}
      end
    end

    @impl true
    def stream(messages, tools, config, _on_chunk), do: complete(messages, tools, config)
  end

  defmodule FailingSecondCompactionProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, _tools, config) do
      call_number = Agent.get_and_update(config.sequence, fn count -> {count + 1, count + 1} end)

      if rem(call_number, 2) == 1 do
        {:ok,
         %{
           stop_reason: :end_turn,
           messages: [Message.assistant("ROUND1-ONLY")],
           usage: %{input_tokens: 1, output_tokens: 1}
         }}
      else
        {:error, :second_compaction_failed}
      end
    end

    @impl true
    def stream(messages, tools, config, _on_chunk), do: complete(messages, tools, config)
  end

  defmodule SecretSummaryProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, _tools, config) do
      {:ok,
       %{
         stop_reason: :end_turn,
         messages: [Message.assistant(config.api_key)],
         usage: %{input_tokens: 1, output_tokens: 1}
       }}
    end

    @impl true
    def stream(messages, tools, config, _on_chunk), do: complete(messages, tools, config)
  end

  defmodule SecretRaisingProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, _tools, config), do: raise("provider failure #{config.api_key}")

    @impl true
    def stream(messages, tools, config, _on_chunk), do: complete(messages, tools, config)
  end

  test "paired summary arms use the production compactor seam and retain request evidence" do
    root = Path.join(System.tmp_dir!(), "eval-runner-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    evaluation_case = %{
      id: "summary_pair",
      description: "paired compactor",
      kind: :summary,
      rounds: [
        [
          %{role: :user, content: "original request"},
          %{role: :assistant, content: "ack"},
          %{role: :user, content: "retain marker"},
          %{role: :assistant, content: "still working"}
        ],
        [
          %{role: :user, content: "second checkpoint input"},
          %{role: :assistant, content: "second checkpoint ack"},
          %{role: :user, content: "retain earlier checkpoint"},
          %{role: :assistant, content: "ready again"}
        ]
      ],
      probes: [
        %{
          id: "candidate_marker",
          kind: "exact",
          target: "summary",
          text: "CANDIDATE-OK",
          expect: "present"
        }
      ],
      evidence_files: []
    }

    options = %{
      repetitions: 1,
      cases: [evaluation_case],
      case_path: "priv/evals/summary_agent_cases.json",
      candidate_path: "priv/evals/candidate.example.json",
      candidate: %{
        "version" => "test",
        "summary" => %{"system" => "candidate summary system", "user" => "candidate user"},
        "agent" => %{"system" => "candidate agent"}
      },
      model: %{
        composite_id: "test/model",
        provider_id: "test",
        model_id: "model",
        reasoning: "medium",
        provider: SummaryProvider,
        provider_config: %{}
      },
      judge: nil,
      budget: %{context_window: 10_000, max_turns: 2, timeout_ms: 5_000, max_output_tokens: 100},
      data_root: Path.join(root, "data"),
      workspace_root: Path.join(root, "workspaces")
    }

    assert {:ok, artifact} = Runner.run(options)
    assert [current, candidate] = artifact.runs
    assert current.task_status == "completed"
    assert candidate.task_status == "completed"
    assert current.evidence["summary"] == "CURRENT-OK"
    assert candidate.evidence["summary"] == "CANDIDATE-OK"
    assert current.usage == %{input_tokens: 22, output_tokens: 6, unknown: false}

    assert [%{system_prompt_sha256: current_hash}, %{system_prompt_sha256: current_hash}] =
             request_values(current)

    assert [%{system_prompt_sha256: candidate_hash}, %{system_prompt_sha256: candidate_hash}] =
             request_values(candidate)

    assert current_hash != candidate_hash
    assert [%{verdict: "observed_improvement"}] = artifact.comparisons
  end

  test "configured credential values are scrubbed from task evidence, errors, and written artifacts" do
    root = Path.join(System.tmp_dir!(), "eval-secret-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    secret = "opaque-evaluation-provider-credential"

    evaluation_case = %{
      id: "secret_boundary",
      description: "credential boundary",
      kind: :summary,
      rounds: [[%{role: :user, content: "request"}, %{role: :assistant, content: "ack"}]],
      probes: [
        %{id: "redacted", kind: "exact", target: "summary", text: "[REDACTED]", expect: "present"}
      ],
      evidence_files: []
    }

    success_options =
      summary_options(root, evaluation_case, SecretSummaryProvider, %{api_key: secret})

    assert {:ok, success} = Runner.run(success_options)
    refute Handbean.JSON.encode!(success) =~ secret
    assert Enum.all?(success.runs, &(&1.evidence["summary"] == "[REDACTED]"))

    failure_options =
      summary_options(root, evaluation_case, SecretRaisingProvider, %{api_key: secret})

    assert {:ok, failure} = Runner.run(failure_options)
    refute Handbean.JSON.encode!(failure) =~ secret
    assert Enum.all?(failure.runs, &(&1.task_error =~ "[REDACTED]"))

    assert {:ok, paths} = Artifact.write(Path.join(root, "artifact"), failure)
    refute File.read!(paths.artifact) =~ secret
    refute File.read!(paths.report) =~ secret
  end

  test "a failed later compaction cannot reuse the earlier summary as success" do
    root = Path.join(System.tmp_dir!(), "eval-fallback-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, sequence} = Agent.start_link(fn -> 0 end)

    evaluation_case = %{
      id: "summary_later_failure",
      description: "later compaction failure",
      kind: :summary,
      rounds: [
        [%{role: :user, content: "first"}, %{role: :assistant, content: "ack"}],
        [
          %{role: :user, content: "second-round unique fact ROUND2-UNIQUE"},
          %{role: :assistant, content: "ack two"}
        ]
      ],
      probes: [
        %{
          id: "new_fact",
          kind: "exact",
          target: "summary",
          text: "ROUND2-UNIQUE",
          expect: "present"
        }
      ],
      evidence_files: []
    }

    options =
      summary_options(root, evaluation_case, FailingSecondCompactionProvider, %{
        sequence: sequence,
        max_retries: 0
      })

    assert {:ok, artifact} = Runner.run(options)

    assert Enum.all?(artifact.runs, fn run ->
             run.task_status == "failed" and run.task_error =~ "summary_compaction_failed" and
               run.probes == [] and
               run.usage == %{input_tokens: 1, output_tokens: 1, unknown: true}
           end)
  end

  test "summary timeout retains the provider request evidence" do
    root = Path.join(System.tmp_dir!(), "eval-timeout-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    evaluation_case = %{
      id: "summary_timeout",
      description: "bounded summary",
      kind: :summary,
      rounds: [[%{role: :user, content: "request"}, %{role: :assistant, content: "ack"}]],
      probes: [
        %{id: "summary", kind: "exact", target: "summary", text: "done", expect: "present"}
      ],
      evidence_files: []
    }

    options = %{
      repetitions: 1,
      cases: [evaluation_case],
      case_path: "priv/evals/summary_agent_cases.json",
      candidate_path: "priv/evals/candidate.example.json",
      candidate: %{
        "version" => "test",
        "summary" => %{"system" => "candidate summary system", "user" => "candidate user"},
        "agent" => %{"system" => "candidate agent"}
      },
      model: %{
        composite_id: "test/hanging",
        provider_id: "test",
        model_id: "hanging",
        reasoning: "medium",
        provider: HangingProvider,
        provider_config: %{}
      },
      judge: nil,
      budget: %{context_window: 10_000, max_turns: 2, timeout_ms: 25, max_output_tokens: 100},
      data_root: Path.join(root, "data"),
      workspace_root: Path.join(root, "workspaces")
    }

    assert {:ok, artifact} = Runner.run(options)

    assert Enum.all?(artifact.runs, fn run ->
             run.task_status == "failed" and run.task_error =~ "summary_timeout" and
               run.usage == %{input_tokens: 0, output_tokens: 0, unknown: true} and
               Enum.any?(run.provider_calls, &(&1.kind == "request"))
           end)
  end

  test "rejudge preserves task outcomes while replacing probe verdicts and comparisons" do
    artifact = %{
      "schema_version" => 1,
      "runs" => [
        saved_run("current", nil),
        saved_run("candidate", nil)
      ],
      "comparisons" => []
    }

    # No judge configuration is itself a valid rejudge operation: semantic probes
    # become explicitly unjudged rather than changing the completed task outcome.
    assert {:ok, rescored} = Runner.rejudge(artifact, nil)
    assert Enum.all?(rescored["runs"], &(&1["task_status"] == "completed"))

    assert Enum.all?(rescored["runs"], fn run ->
             [probe] = run["probes"]
             is_nil(probe.passed) and probe.judge.status == "unjudged"
           end)

    assert [comparison] = rescored["comparisons"]
    assert comparison.verdict == "insufficient_evidence"
  end

  defp summary_options(root, evaluation_case, provider, provider_config) do
    %{
      repetitions: 1,
      cases: [evaluation_case],
      case_path: "priv/evals/summary_agent_cases.json",
      candidate_path: "priv/evals/candidate.example.json",
      candidate: %{
        "version" => "test",
        "summary" => %{"system" => "candidate summary system", "user" => "candidate user"},
        "agent" => %{"system" => "candidate agent"}
      },
      model: %{
        composite_id: "test/model",
        provider_id: "test",
        model_id: "model",
        reasoning: "medium",
        provider: provider,
        provider_config: provider_config
      },
      judge: nil,
      budget: %{
        context_window: 10_000,
        max_turns: 2,
        timeout_ms: 5_000,
        max_output_tokens: 100
      },
      data_root: Path.join(root, "data"),
      workspace_root: Path.join(root, "workspaces")
    }
  end

  defp request_values(run) do
    run.provider_calls
    |> Enum.filter(&(&1.kind == "request"))
    |> Enum.map(& &1.value)
  end

  defp saved_run(arm, passed) do
    %{
      "case_id" => "saved_case",
      "arm" => arm,
      "repetition" => 1,
      "task_status" => "completed",
      "evidence" => %{"summary" => "The active marker is KEEP-1"},
      "probes" => [
        %{
          "id" => "active",
          "kind" => "fact",
          "target" => "summary",
          "text" => "KEEP-1 is active",
          "expect" => "fact",
          "passed" => passed
        }
      ]
    }
  end
end

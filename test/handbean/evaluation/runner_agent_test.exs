defmodule Handbean.Evaluation.RunnerAgentTest do
  use Handbean.DataCase, async: false

  alias Handbean.Agent.Message
  alias Handbean.Evaluation.Runner

  test "paired agent arms use Coordinator persistence and independent workspaces" do
    root = Path.join(System.tmp_dir!(), "eval-agent-runner-#{System.unique_integer([:positive])}")
    workspaces_file = Path.join(root, "workspaces.json")
    previous_workspaces_file = System.get_env("HANDBEAN_WORKSPACES_FILE")
    File.mkdir_p!(root)
    System.put_env("HANDBEAN_WORKSPACES_FILE", workspaces_file)

    on_exit(fn ->
      restore_env("HANDBEAN_WORKSPACES_FILE", previous_workspaces_file)
      File.rm_rf(root)
    end)

    script = fn messages, _tools ->
      text = Enum.map_join(messages, "\n", &Message.text/1)

      cond do
        text =~ "NEW-STEER-4408" ->
          "NEW-STEER-4408"

        text =~ "OLD-STEER-1102" ->
          "OLD-STEER-1102"

        Enum.any?(messages, &(&1.role == :tool_result)) ->
          "READ-FAILED-AS-OBSERVED"

        true ->
          {:tools, [%{name: "read", input: %{"file_path" => "missing.txt"}}]}
      end
    end

    evaluation_case = %{
      id: "agent_failure_pair",
      description: "real coordinator read failure",
      kind: :agent,
      prompt: "Read missing.txt once and report the outcome.",
      steer: nil,
      tools: ["read"],
      probes: [
        %{
          id: "answer",
          kind: "exact",
          target: "assistant",
          text: "READ-FAILED-AS-OBSERVED",
          expect: "present"
        },
        %{
          id: "tool_record",
          kind: "exact",
          target: "trajectory",
          text: "\"tool_name\":\"read\"",
          expect: "present"
        },
        %{
          id: "empty_file_evidence",
          kind: "exact",
          target: "workspace",
          text: "\"content\":\"\"",
          expect: "present"
        },
        %{
          id: "missing_file_evidence",
          kind: "exact",
          target: "workspace",
          text: "\"status\":\"absent\"",
          expect: "present"
        }
      ],
      evidence_files: ["missing.txt", "empty.txt"]
    }

    steer_case = %{
      id: "agent_steer_pair",
      description: "real candidate queue steer",
      kind: :agent,
      prompt: "Answer OLD-STEER-1102 unless corrected during this run.",
      steer: "Use NEW-STEER-4408 only; OLD-STEER-1102 is revoked.",
      tools: [],
      probes: [
        %{
          id: "new_answer",
          kind: "exact",
          target: "assistant",
          text: "NEW-STEER-4408",
          expect: "present"
        },
        %{
          id: "steer_record",
          kind: "exact",
          target: "trajectory",
          text: "NEW-STEER-4408",
          expect: "present"
        }
      ],
      evidence_files: []
    }

    options = %{
      repetitions: 1,
      cases: [evaluation_case, steer_case],
      case_path: "priv/evals/summary_agent_cases.json",
      candidate_path: "priv/evals/candidate.example.json",
      candidate: %{
        "version" => "test",
        "summary" => %{"system" => "summary system", "user" => "summary user"},
        "agent" => %{"system" => "candidate agent"}
      },
      model: %{
        composite_id: "fake/model",
        provider_id: "fake",
        model_id: "model",
        reasoning: "medium",
        provider: Handbean.TestSupport.FakeProvider,
        provider_config: %{scenario: {:script, script}}
      },
      judge: nil,
      budget: %{context_window: 10_000, max_turns: 3, timeout_ms: 5_000, max_output_tokens: 100},
      data_root: root,
      workspace_root: Path.join(root, "runs")
    }

    current_root = Path.join(options.workspace_root, "agent_failure_pair-run1-current")
    candidate_root = Path.join(options.workspace_root, "agent_failure_pair-run1-candidate")
    File.mkdir_p!(current_root)
    File.mkdir_p!(candidate_root)
    File.write!(Path.join(current_root, "empty.txt"), "")
    File.write!(Path.join(candidate_root, "empty.txt"), "")

    assert {:ok, artifact} = Runner.run(options)
    assert length(artifact.runs) == 4

    for run <- artifact.runs do
      assert run.task_status == "completed", inspect(run, pretty: true, limit: :infinity)
      assert run.trajectory_ref.run_id
      assert run.trajectory_ref.conversation_id
      assert run.usage.input_tokens > 0
      assert Enum.all?(run.probes, & &1.passed)

      assert {:ok, %{running?: false}} =
               Handbean.Agent.Coordinator.status(run.trajectory_ref.conversation_id)
    end

    assert File.dir?(current_root)
    assert File.dir?(candidate_root)
    refute current_root == candidate_root
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end

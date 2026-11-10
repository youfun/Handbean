defmodule Handbean.Agent.AdvisorTest do
  use Handbean.DataCase, async: false

  alias Handbean.Agent.{Advisor, Config, State}
  alias Handbean.Agent.Delegation.Policy
  alias Handbean.Agent.Subagent.Profile
  alias Handbean.Agent.Turn.Completion
  alias Handbean.{Artifacts, ConversationStore}
  alias Handbean.Tool.Builtin.Advisor, as: AdvisorTool
  alias Handbean.Tool.Builtin.TaskStatus

  # Failure list:
  # - the Delegation wrapper JSON is not the advisor verdict
  # - the child report string is what consult and review parse
  # - pass verdicts with unmet criteria, findings, or calibration blockers must be rejected
  # - questionable goals or human decisions must halt auto-repair and surface calibration questions

  test "advisor availability follows the active provider and resolved model through switches" do
    pin = %{
      composite_id: "catalog/model-b",
      provider_id: "catalog",
      model_id: "model-b",
      reasoning: "high",
      source: :workspace,
      available: true
    }

    original =
      Config.from_opts(
        model: "model-a",
        provider_config: %{provider_key: "catalog"},
        advisor: pin,
        system_prompt: "base"
      )

    assert Advisor.tool_visible?(original.advisor)
    assert original.system_prompt =~ "An advisor tool is available"

    same =
      Config.reconfigure_model(original,
        model: "model-b",
        provider_config: %{provider_key: "catalog"},
        reasoning_level: "low"
      )

    assert same.advisor.available == false
    assert same.advisor.reason == :same_model
    assert same.advisor.composite_id == "catalog/model-b"
    refute Advisor.tool_visible?(same.advisor)
    assert same.system_prompt =~ "same model"
    refute same.system_prompt =~ "An advisor tool is available"

    restored =
      Config.reconfigure_model(%{same | system_prompt: same.system_prompt <> "\nruntime-marker"},
        model: "model-a",
        provider_config: %{provider_key: "catalog"}
      )

    assert Advisor.tool_visible?(restored.advisor)
    assert restored.system_prompt =~ "An advisor tool is available"
    refute restored.system_prompt =~ "same model"
    assert restored.system_prompt =~ "runtime-marker"
  end

  test "consult and review use the same advisor budget" do
    for kind <- [:consult, :review] do
      profile = Profile.advisor(kind)

      assert profile.timeout_ms == 300_000
      assert profile.max_turns == 8
      assert Policy.budget(:advisor, kind) == {:ok, 300_000}
    end

    assert Advisor.consult_timeout_ms() == 300_000
    assert Advisor.review_timeout_ms() == 300_000
    assert AdvisorTool.timeout_ms() == 300_000
  end

  test "child_text returns the advisor report, not the delegation wrapper" do
    wrapper = %{
      status: :completed,
      child_conversation_id: "child",
      report: ~s({"verdict":"pass","findings":[]})
    }

    assert Advisor.child_text({:ok, "Delegated report\n{}", wrapper}) ==
             ~s({"verdict":"pass","findings":[]})
  end

  test "a wrapper without a report is not treated as advisor text" do
    assert Advisor.child_text({:ok, ~s({"status":"completed"}), %{status: :completed}}) == nil
  end

  test "follow-up guidance permits replacement only when the original advisor is unavailable" do
    for description <- [AdvisorTool.description(), TaskStatus.description()] do
      assert description =~ "first"
      assert description =~ "exact"
      assert description =~ "unavailable to this conversation"
      assert description =~ "prior review"
      assert description =~ "current changes"
      refute description =~ "Never call advisor"
      refute description =~ "do not create a new advisor"
    end

    assert AdvisorTool.description() =~
             "Do not replace an accessible advisor merely to seek a different judgment"
  end

  test "sync_state binds durable goal artifact criteria and version into advisor state and digest" do
    conv_id = "advisor-goal-#{System.unique_integer([:positive])}"
    assert {:ok, _} = ConversationStore.create_free(id: conv_id)

    assert {:ok, doc} =
             Artifacts.write(
               conv_id,
               "goal",
               %{
                 title: "验收目标",
                 content: "保持单一运行时状态机。\n\n- [ ] 同步 Artifacts checklist\n- [x] 校验结构化 verdict\n"
               },
               nil,
               "user"
             )

    state =
      Config.from_opts(advisor: %{mode: :review}, context: %{conversation_id: conv_id})
      |> State.init("请完成目标")
      |> Advisor.sync_state(conversation_id: conv_id)

    assert state.advisor.goal_artifact_id == doc.id
    assert state.advisor.goal_slug == "goal"
    assert state.advisor.goal_title == "验收目标"
    assert state.advisor.goal_last_edited_by == "user"
    assert state.advisor.criteria_version == 1

    assert [
             %{id: "C1", line: 3, text: "同步 Artifacts checklist", checked: false},
             %{id: "C2", line: 4, text: "校验结构化 verdict", checked: true}
           ] = state.advisor.criteria

    digest_v1 = Completion.artifact_digest(state)
    prompt = Advisor.review_prompt(state, digest_v1)

    assert prompt =~ "Session goal artifact (goal, rev 1, last_edited_by user — 验收目标):"
    assert prompt =~ "- [ ] C1 (line 3): 同步 Artifacts checklist"
    assert prompt =~ "- [x] C2 (line 4): 校验结构化 verdict"

    assert {:ok, _} =
             Artifacts.set_task_checked(conv_id, doc.id, 0, true, 1, "agent")

    state_v2 = Advisor.sync_state(state, conversation_id: conv_id)
    assert state_v2.advisor.criteria_version == 2
    assert Enum.all?(state_v2.advisor.criteria, & &1.checked)
    assert Completion.artifact_digest(state_v2) != digest_v1
  end

  test "validate_verdict enforces criterion evidence and blocker invariants" do
    assert {:error, :pass_with_unmet_criteria} =
             Advisor.validate_verdict(%{
               "verdict" => "pass",
               "criteria" => [
                 %{"id" => "C1", "pass" => true, "evidence" => "lib/a.ex:1"},
                 %{"id" => "C2", "pass" => false, "evidence" => "missing test"}
               ],
               "findings" => []
             })

    assert {:error, :pass_with_blocker} =
             Advisor.validate_verdict(%{
               "verdict" => "pass",
               "goal_questionable" => true,
               "findings" => []
             })

    assert {:error, :invalid_blocker_kind} =
             Advisor.validate_verdict(%{
               "verdict" => "blocked",
               "blocker_kind" => "unknown_kind"
             })

    assert {:ok, verdict} =
             Advisor.validate_verdict(%{
               "verdict" => "blocked",
               "blocker_kind" => "goal_questionable",
               "question" => "目标要求纯内存存储但约束要求重启恢复，以哪个为准？",
               "reason" => "目标约束冲突"
             })

    assert verdict.verdict == :blocked
    assert verdict.blocker_kind == :goal_questionable
    assert verdict.question == "目标要求纯内存存储但约束要求重启恢复，以哪个为准？"
  end

  test "gate halts auto-repair when goal is questionable or human decision is required" do
    base =
      :review
      |> Advisor.initial_state()
      |> Map.merge(%{artifact_digest: "digest-1", request_id: "req-1"})

    {:ok, questionable} =
      Advisor.validate_verdict(%{
        "verdict" => "revise",
        "goalItselfQuestionable" => true,
        "question" => "是否允许破坏旧版配置格式？",
        "findings" => [%{"criterion_id" => "C1", "impact" => "兼容性策略未定"}]
      })

    assert {:blocked, blocked_state} = Advisor.gate(base, questionable, "digest-1", "req-1")
    assert blocked_state.verdict == :blocked
    assert blocked_state.repairs == 0
    assert blocked_state.blocker_kind == :goal_questionable
    assert blocked_state.blocker_question == "是否允许破坏旧版配置格式？"

    assert Advisor.format_blocked(questionable) ==
             "目标需校准: 是否允许破坏旧版配置格式？"

    {:ok, human_decision} =
      Advisor.validate_verdict(%{
        "verdict" => "blocked",
        "blocker_kind" => "human_decision",
        "question" => "请选择保留 SQLite 还是迁移到外部存储"
      })

    assert {:blocked, decision_state} = Advisor.gate(base, human_decision, "digest-1", "req-1")
    assert decision_state.blocker_kind == :human_decision

    assert Advisor.format_blocked(human_decision) ==
             "需人工确认: 请选择保留 SQLite 还是迁移到外部存储"
  end

  test "validate_verdict and gate require per-criterion pass and evidence for every expected criterion" do
    expected = [
      %{id: "C1", index: 0, line: 1, text: "run mix test", checked: false},
      %{id: "C2", index: 1, line: 2, text: "update changelog", checked: false}
    ]

    assert {:error, :pass_with_unmet_criteria} =
             Advisor.validate_verdict(
               %{"verdict" => "pass", "criteria" => [], "findings" => []},
               expected
             )

    assert {:error, :pass_with_unmet_criteria} =
             Advisor.validate_verdict(
               %{
                 "verdict" => "pass",
                 "criteria" => [%{"id" => "C1", "pass" => true, "evidence" => "mix test passed"}],
                 "findings" => []
               },
               expected
             )

    assert {:error, :pass_with_unmet_criteria} =
             Advisor.validate_verdict(
               %{
                 "verdict" => "pass",
                 "criteria" => [
                   %{"id" => "C1", "pass" => true, "evidence" => "mix test passed"},
                   %{"id" => "C2", "pass" => true, "evidence" => "   "}
                 ],
                 "findings" => []
               },
               expected
             )

    assert {:ok, complete_verdict} =
             Advisor.validate_verdict(
               %{
                 "verdict" => "pass",
                 "criteria" => [
                   %{"id" => "C1", "pass" => true, "evidence" => "mix test passed"},
                   %{"id" => "C2", "pass" => true, "evidence" => "CHANGELOG.md updated"}
                 ],
                 "findings" => []
               },
               expected
             )

    advisor =
      :review
      |> Advisor.initial_state()
      |> Map.merge(%{criteria: expected, artifact_digest: "digest-1", request_id: "req-1"})

    assert {:pass, passed} = Advisor.gate(advisor, complete_verdict, "digest-1", "req-1")
    assert passed.verdict == :pass

    incomplete_verdict = %{
      complete_verdict
      | criteria: [%{"id" => "C1", "pass" => true, "evidence" => "mix test passed"}]
    }

    assert {:blocked, blocked} = Advisor.gate(advisor, incomplete_verdict, "digest-1", "req-1")
    assert blocked.verdict == :blocked
  end

  test "sync_criteria records contract_error and gate fails closed when goal contract cannot be read" do
    {:ok, conv} = Handbean.ConversationStore.create_free(title: "Pending delete goal test")
    conv_id = conv["id"]

    {:ok, goal} =
      Handbean.Artifacts.write(
        conv_id,
        "goal",
        %{title: "Goal", content: "- [ ] keep contract synced\n"},
        nil,
        "user"
      )

    synced = Advisor.sync_criteria(Advisor.initial_state(:review), conv_id)
    assert synced.goal_artifact_id == goal.id
    assert synced.contract_error == nil

    assert {:ok, [^conv_id]} = Handbean.ConversationStore.Deletion.request(conv_id)

    errored = Advisor.sync_criteria(synced, conv_id)
    assert errored.contract_error == :conversation_pending_delete

    {:ok, verdict} =
      Advisor.validate_verdict(
        %{
          "verdict" => "pass",
          "criteria" => [%{"id" => "C1", "pass" => true, "evidence" => "verified"}],
          "findings" => []
        },
        errored.criteria
      )

    assert {:blocked, blocked} =
             Advisor.gate(
               %{errored | artifact_digest: "digest-1", request_id: "req-1"},
               verdict,
               "digest-1",
               "req-1"
             )

    assert blocked.verdict == :blocked
  end
end

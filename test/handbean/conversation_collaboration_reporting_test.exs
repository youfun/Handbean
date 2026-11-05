defmodule Handbean.ConversationCollaborationReportingTest do
  use Handbean.DataCase, async: false

  alias Handbean.ConversationCollaborationSupport, as: Support
  alias Handbean.ConversationCollaborationSupport.FailingInboundStore
  alias Handbean.{ConversationStore, ConversationTranscriptStore}
  alias Handbean.Conversations.Collaboration

  setup do
    fixture = Support.setup()

    :ok =
      ConversationStore.record_run_start(fixture.source, %{
        run_id: "source-run",
        model: "fake/fake-model"
      })

    fixture
  end

  test "progress does not fulfill a request and repeated completion is idempotent", c do
    {:ok, request} =
      Collaboration.send_message(
        %{
          "conversation" => c.target,
          "message" => "Do the work",
          "request_id" => "progress-task"
        },
        c.context
      )

    assert_receive {:held, _, _}, 2_000
    {:ok, target_status} = Handbean.Agent.Runner.status(c.target)
    target_context = %{c.context | conversation_id: c.target, run_id: target_status.run_id}

    assert {:ok, _progress} =
             Collaboration.send_message(
               %{
                 "conversation" => c.source,
                 "message" => "Halfway done",
                 "request_id" => "progress-update",
                 "handoff_id" => request.handoff_id,
                 "purpose" => "progress"
               },
               target_context
             )

    assert_receive {:held, _, _}, 2_000
    {:ok, source_status} = Handbean.Agent.Runner.status(c.source)

    {:ok, _} =
      ConversationTranscriptStore.append(c.target, %{
        "id" => "unique-final",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "direction" => "outbound",
        "run_id" => target_status.run_id,
        "phase" => "final",
        "status" => "completed",
        "content" => "UNIQUELY ATTRIBUTABLE FINAL"
      })

    assert :ok =
             Collaboration.completed(c.target, %{status: :completed},
               run_id: target_status.run_id,
               workspace_path: c.context.conversation_run_opts[:workspace_path]
             )

    assert :ok =
             Collaboration.completed(c.target, %{status: :completed},
               run_id: target_status.run_id,
               workspace_path: c.context.conversation_run_opts[:workspace_path]
             )

    {:ok, target_entries} = ConversationTranscriptStore.list(c.target)

    reports =
      Enum.filter(target_entries, fn entry ->
        entry["content_type"] == "conversation_handoff" and entry["automatic_report"] == true
      end)

    assert [report] = reports
    assert report["purpose"] == "result"
    assert report["covered_inbound_ids"] == [request.message_id]
    assert report["content"] =~ "UNIQUELY ATTRIBUTABLE FINAL"

    {:ok, source_entries} = ConversationTranscriptStore.list(c.source)
    automatic = Enum.find(source_entries, &(get_in(&1, ["origin", "automatic_report"]) == true))
    assert get_in(automatic, ["origin", "purpose"]) == "result"
    refute get_in(automatic, ["origin", "expect_report"])

    :ok =
      Handbean.Agent.TranscriptPersistence.handle_event(
        c.source,
        {:candidate_message_injected, %{message_ids: [automatic["id"]]}},
        run_id: source_status.run_id
      )

    outbound_before = Enum.count(source_entries, &(&1["content_type"] == "conversation_handoff"))

    assert :ok =
             Collaboration.completed(c.source, %{status: :completed},
               run_id: source_status.run_id,
               workspace_path: c.context.conversation_run_opts[:workspace_path]
             )

    {:ok, source_entries_after} = ConversationTranscriptStore.list(c.source)

    assert Enum.count(source_entries_after, &(&1["content_type"] == "conversation_handoff")) ==
             outbound_before
  end

  test "reverse requests and results require explicit purpose and cover only requests already consumed",
       c do
    {:ok, handoff} =
      Collaboration.send_message(
        %{"conversation" => c.target, "message" => "Initial task", "request_id" => "round-trip"},
        c.context
      )

    assert_receive {:held, _, _}, 2_000
    {:ok, target_status} = Handbean.Agent.Runner.status(c.target)
    target_context = %{c.context | conversation_id: c.target, run_id: target_status.run_id}

    {:ok, first_question} =
      Collaboration.send_message(
        %{
          "conversation" => c.source,
          "message" => "Need clarification one",
          "request_id" => "clarify-one",
          "handoff_id" => handoff.handoff_id,
          "purpose" => "request"
        },
        target_context
      )

    assert_receive {:held, _, _}, 2_000
    {:ok, source_status} = Handbean.Agent.Runner.status(c.source)
    source_context = %{c.context | run_id: source_status.run_id}

    {:ok, first_answer} =
      Collaboration.send_message(
        %{
          "conversation" => c.target,
          "message" => "First answer",
          "request_id" => "answer-one",
          "handoff_id" => handoff.handoff_id,
          "purpose" => "result"
        },
        source_context
      )

    {:ok, second_question} =
      Collaboration.send_message(
        %{
          "conversation" => c.source,
          "message" => "Need clarification two",
          "request_id" => "clarify-two",
          "handoff_id" => handoff.handoff_id,
          "purpose" => "request"
        },
        target_context
      )

    :ok =
      Handbean.Agent.TranscriptPersistence.handle_event(
        c.source,
        {:candidate_message_injected, %{message_ids: [second_question.message_id]}},
        run_id: source_status.run_id
      )

    {:ok, source_entries} = ConversationTranscriptStore.list(c.source)
    first_result = Enum.find(source_entries, &(&1["id"] == first_answer.message_id))
    assert first_result["covered_inbound_ids"] == [first_question.message_id]
    refute second_question.message_id in first_result["covered_inbound_ids"]

    assert :ok =
             Collaboration.completed(c.source, %{status: :completed},
               run_id: source_status.run_id,
               workspace_path: c.context.conversation_run_opts[:workspace_path]
             )

    {:ok, source_entries} = ConversationTranscriptStore.list(c.source)
    automatic = Enum.find(source_entries, &(&1["automatic_report"] == true))
    assert automatic["covered_inbound_ids"] == [second_question.message_id]
  end

  test "a non-completed terminal status is reported even after an explicit result", c do
    {:ok, request} =
      Collaboration.send_message(
        %{"conversation" => c.target, "message" => "May halt", "request_id" => "halt-task"},
        c.context
      )

    assert_receive {:held, _, _}, 2_000
    {:ok, target_status} = Handbean.Agent.Runner.status(c.target)
    target_context = %{c.context | conversation_id: c.target, run_id: target_status.run_id}

    assert {:ok, _} =
             Collaboration.send_message(
               %{
                 "conversation" => c.source,
                 "message" => "Partial result",
                 "request_id" => "halt-partial",
                 "handoff_id" => request.handoff_id,
                 "purpose" => "result"
               },
               target_context
             )

    assert_receive {:held, _, _}, 2_000

    assert :ok =
             Collaboration.completed(c.target, %{status: :max_turns},
               run_id: target_status.run_id,
               workspace_path: c.context.conversation_run_opts[:workspace_path]
             )

    {:ok, entries} = ConversationTranscriptStore.list(c.target)
    report = Enum.find(entries, &(&1["automatic_report"] == true))
    assert report["purpose"] == "notification"
    assert report["content"] =~ "max_turns"
    refute report["content"] =~ "Partial result"
  end

  test "legacy entries are not retroactively reported and delegated task ownership does not double report",
       c do
    for {id, purpose, expect_report} <- [
          {"legacy-consumed", nil, nil},
          {"delegation-owned", "request", true}
        ] do
      origin =
        %{
          "kind" => "conversation",
          "conversation_id" => c.source,
          "handoff_id" => "historical-handoff"
        }
        |> Map.put("purpose", purpose)
        |> Map.put("expect_report", expect_report)

      {:ok, _} =
        ConversationTranscriptStore.append(c.target, %{
          "id" => id,
          "content_type" => "user_msg",
          "message_type" => "user",
          "role" => "user",
          "direction" => "inbound",
          "content" => id,
          "consumption" => "consumed",
          "consumed_run_id" => id,
          "origin" => origin
        })
    end

    assert :ok =
             Collaboration.completed(c.target, %{status: :completed}, run_id: "legacy-consumed")

    assert :ok =
             Collaboration.completed(c.target, %{status: :completed},
               run_id: "delegation-owned",
               delegated?: true
             )

    {:ok, entries} = ConversationTranscriptStore.list(c.target)
    refute Enum.any?(entries, &(&1["content_type"] == "conversation_handoff"))
  end

  test "handoff status distinguishes queryable, received, consumed, and unknown delivery", c do
    {:ok, _seed} =
      Collaboration.send_message(
        %{
          "conversation" => c.target,
          "message" => "Keep the target run active",
          "request_id" => "status-seed"
        },
        c.context
      )

    assert_receive {:held, _, _}, 2_000

    {:ok, receipt} =
      Collaboration.send_message(
        %{
          "conversation" => c.target,
          "message" => "Track this handoff",
          "request_id" => "tracked-handoff"
        },
        c.context
      )

    assert {:ok,
            %{
              result_queryable?: true,
              delivery: :confirmed,
              receipt: :received,
              consumption: :pending,
              target_run_id: target_run_id
            }} = Collaboration.handoff_status(receipt.message_id, c.context)

    assert is_binary(target_run_id)

    :ok =
      Handbean.Agent.TranscriptPersistence.handle_event(
        c.target,
        {:candidate_message_injected, %{message_ids: [receipt.message_id]}},
        run_id: target_run_id
      )

    assert {:ok,
            %{
              result_queryable?: true,
              delivery: :confirmed,
              receipt: :received,
              consumption: :consumed,
              consumed_run_id: ^target_run_id
            }} = Collaboration.handoff_status(receipt.message_id, c.context)

    {:ok, intruder} = ConversationStore.create("ws")
    intruder_context = %{c.context | conversation_id: intruder["id"]}

    assert {:error, :not_found} =
             Collaboration.handoff_status(receipt.message_id, intruder_context)

    unknown_context = %{
      c.context
      | conversation_run_opts:
          Keyword.put(c.context.conversation_run_opts, :transcript_store, FailingInboundStore)
    }

    {:ok, unknown} =
      Collaboration.send_message(
        %{
          "conversation" => c.target,
          "message" => "Do not retry this uncertain dispatch",
          "request_id" => "unknown-handoff",
          "deliver_as" => "follow_up"
        },
        unknown_context
      )

    assert {:ok,
            %{
              result_queryable?: true,
              delivery: :unknown,
              receipt: :not_received,
              consumption: :unknown,
              target_run_id: nil
            }} = Collaboration.handoff_status(unknown.message_id, c.context)
  end

  test "an uncertain explicit result is not replayed or replaced by an automatic report", c do
    {:ok, request} =
      Collaboration.send_message(
        %{
          "conversation" => c.target,
          "message" => "Uncertain result task",
          "request_id" => "uncertain-task"
        },
        c.context
      )

    assert_receive {:held, _, _}, 2_000
    {:ok, target_status} = Handbean.Agent.Runner.status(c.target)

    target_context = %{
      c.context
      | conversation_id: c.target,
        run_id: target_status.run_id,
        conversation_run_opts:
          Keyword.put(c.context.conversation_run_opts, :transcript_store, FailingInboundStore)
    }

    result_input = %{
      "conversation" => c.source,
      "message" => "Uncertain explicit result",
      "request_id" => "uncertain-result",
      "handoff_id" => request.handoff_id,
      "purpose" => "result"
    }

    assert {:ok, %{delivery: "delivery_unknown"} = uncertain} =
             Collaboration.send_message(result_input, target_context)

    assert {:ok, ^uncertain} = Collaboration.send_message(result_input, target_context)

    assert :ok =
             Collaboration.completed(c.target, %{status: :completed},
               run_id: target_status.run_id,
               workspace_path: c.context.conversation_run_opts[:workspace_path]
             )

    {:ok, entries} = ConversationTranscriptStore.list(c.target)
    assert Enum.count(entries, &(&1["content_type"] == "conversation_handoff")) == 1
    [reservation] = Enum.filter(entries, &(&1["content_type"] == "conversation_handoff"))
    assert reservation["delivery_status"] == "delivery_unknown"
    assert reservation["covered_inbound_ids"] == [request.message_id]
    refute reservation["automatic_report"]
  end

  test "recovery completes a terminal delegated report from its pending transcript reservation",
       c do
    run_id = Ecto.UUID.generate()

    {:ok, child} =
      ConversationStore.create("ws",
        visibility: "internal",
        parent_conversation_id: c.source,
        parent_run_id: "source-run",
        parent_tool_call_id: "task-call",
        checkout_path: c.opts[:workspace_path],
        title: "Recoverable subagent"
      )

    assert {:ok, reservation} =
             Collaboration.reserve_delegation_report(child["id"], run_id, c.context)

    assert :ok =
             ConversationStore.record_run_start(child["id"], %{
               run_id: run_id,
               model: "fake/fake-model"
             })

    {:ok, _} =
      ConversationTranscriptStore.append(child["id"], %{
        "id" => "private-commentary",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "direction" => "outbound",
        "run_id" => run_id,
        "phase" => "commentary",
        "status" => "completed",
        "content" => "PRIVATE COMMENTARY MUST NOT BE RECOVERED"
      })

    {:ok, _} =
      ConversationTranscriptStore.append(child["id"], %{
        "id" => "durable-final",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "direction" => "outbound",
        "run_id" => run_id,
        "phase" => "final_answer",
        "status" => "completed",
        "content" => "DURABLE RECOVERED RESULT"
      })

    assert :ok =
             ConversationStore.record_run_end(child["id"], %{
               run_id: run_id,
               status: "completed"
             })

    assert [{pending, "completed"}] =
             Handbean.ConversationTranscriptStore.ConversationStore.pending_delegation_reports()

    assert pending["id"] == reservation.message_id

    assert :ok = Handbean.Agent.TranscriptRecovery.run()

    assert [] ==
             Handbean.ConversationTranscriptStore.ConversationStore.pending_delegation_reports()

    assert_receive {:held, _, %{conversation_id: source_id}}, 2_000
    assert source_id == c.source

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    inbound = Enum.find(parent_entries, &(&1["id"] == reservation.message_id))
    assert inbound["content"] =~ "DURABLE RECOVERED RESULT"
    refute inbound["content"] =~ "PRIVATE COMMENTARY"

    assert {:ok, %{checked: 0, results: []}} = Handbean.Agent.Delegation.recover_reports()
  end

  test "recovery reports a reserved background child that never created a run", c do
    run_id = Ecto.UUID.generate()

    {:ok, child} =
      ConversationStore.create("ws",
        visibility: "internal",
        parent_conversation_id: c.source,
        parent_run_id: "source-run",
        parent_tool_call_id: "task-call",
        checkout_path: c.opts[:workspace_path],
        title: "Never-started subagent"
      )

    assert {:ok, reservation} =
             Collaboration.reserve_delegation_report(child["id"], run_id, c.context)

    assert [{pending, nil}] =
             Handbean.ConversationTranscriptStore.ConversationStore.pending_delegation_reports()

    assert pending["id"] == reservation.message_id
    assert :ok = Handbean.Agent.TranscriptRecovery.run()

    assert_receive {:held, _, %{conversation_id: source_id}}, 2_000
    assert source_id == c.source

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    inbound = Enum.find(parent_entries, &(&1["id"] == reservation.message_id))
    assert inbound["content"] =~ "startup_interrupted"
    assert inbound["content"] =~ "No non-empty final result was persisted"
  end

  test "recovery dispatches an available report that has no dispatch claim", c do
    {child_id, run_id, reservation} = reserve_report(c, "Available before worker")
    message = "PERSISTED REPORT READY FOR FIRST DELIVERY"

    assert {:ok, available} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "content" => message,
               "report_status" => "available",
               "delivery_status" => "not_dispatched"
             })

    assert available["content"] == message

    assert [candidate] =
             Handbean.ConversationTranscriptStore.ConversationStore.undispatched_delegation_reports()

    assert candidate["id"] == reservation.message_id
    assert {:ok, %{checked: 1}} = Handbean.Agent.Delegation.recover_reports()
    assert_receive {:held, _, %{conversation_id: source_id}}, 2_000
    assert source_id == c.source

    assert [] ==
             Handbean.ConversationTranscriptStore.ConversationStore.undispatched_delegation_reports()

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    assert Enum.count(parent_entries, &(&1["id"] == reservation.message_id)) == 1

    assert {:ok, %{checked: 0, results: []}} = Handbean.Agent.Delegation.recover_reports()
    assert {:ok, %{receipt: :received}} = Collaboration.delegation_report_status(child_id, run_id)
  end

  test "recovery does not repeat a report after the dispatch claim is durable", c do
    {child_id, run_id, reservation} = reserve_report(c, "Claimed before dispatch")

    assert {:ok, _claimed} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "content" => "CLAIMED REPORT",
               "report_status" => "available",
               "delivery_status" => "delivery_unknown"
             })

    assert {:ok, child_entry} =
             Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
               child_id,
               reservation.message_id
             )

    assert %{
             "delegation_report" => true,
             "source_run" => ^run_id,
             "target" => target_id
           } = child_entry

    assert target_id == c.source

    assert [] ==
             Handbean.ConversationTranscriptStore.ConversationStore.undispatched_delegation_reports()

    assert {:ok, %{checked: 0, results: []}} = Handbean.Agent.Delegation.recover_reports()
    refute_receive {:held, _, _}, 100

    assert {:ok, %{result_queryable?: true, delivery: :unknown, receipt: :not_received}} =
             Collaboration.delegation_report_status(child_id, run_id)
  end

  test "completion persistence failure schedules automatic first delivery", c do
    :sys.replace_state(Handbean.Agent.TranscriptRecovery, fn state ->
      if is_reference(state.report_retry_timer),
        do: Process.cancel_timer(state.report_retry_timer)

      %{state | report_round: nil, report_retry_timer: nil, report_retry_attempt: 0}
    end)

    assert %{
             report_round: nil,
             report_retry_timer: nil,
             report_retry_attempt: 0
           } = :sys.get_state(Handbean.Agent.TranscriptRecovery)

    {child_id, run_id, reservation} = reserve_report(c, "Completion persistence retry")

    assert :ok =
             ConversationStore.record_run_start(child_id, %{
               run_id: run_id,
               model: "fake/fake-model"
             })

    {:ok, _final} =
      ConversationTranscriptStore.append(child_id, %{
        "id" => "completion-retry-final",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "direction" => "outbound",
        "run_id" => run_id,
        "phase" => "final",
        "status" => "completed",
        "content" => "RECOVER AFTER TRANSIENT COMPLETION FAILURE"
      })

    assert :ok =
             ConversationStore.record_run_end(child_id, %{
               run_id: run_id,
               status: "completed"
             })

    trigger = "delegation_completion_failure_#{System.unique_integer([:positive])}"

    Handbean.Repo.query!("""
    CREATE TRIGGER #{trigger}
    BEFORE UPDATE ON conversation_entries
    WHEN OLD.conversation_id = '#{child_id}'
      AND OLD.entry_id = '#{reservation.message_id}'
      AND json_extract(OLD.payload, '$.report_status') = 'pending'
      AND json_extract(NEW.payload, '$.report_status') = 'available'
    BEGIN
      SELECT RAISE(ABORT, 'forced delegation completion failure');
    END
    """)

    on_exit(fn -> Handbean.Repo.query("DROP TRIGGER IF EXISTS #{trigger}") end)

    assert {:error, _reason} =
             Collaboration.complete_delegation_report(
               child_id,
               run_id,
               "INITIAL COMPLETION ATTEMPT",
               []
             )

    assert {:ok, pending} =
             Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
               child_id,
               reservation.message_id
             )

    assert pending["report_status"] == "pending"
    assert pending["delivery_status"] == "not_dispatched"

    {:ok, parent_entries_before_retry} = ConversationTranscriptStore.list(c.source)
    refute Enum.any?(parent_entries_before_retry, &(&1["id"] == reservation.message_id))
    assert is_reference(await_report_retry_timer(100))

    Handbean.Repo.query!("DROP TRIGGER #{trigger}")

    assert %{delivery: :confirmed} = await_handoff_delivery(child_id, run_id, 200)

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    inbound = Enum.filter(parent_entries, &(&1["id"] == reservation.message_id))
    assert [report] = inbound
    assert report["content"] =~ "RECOVER AFTER TRANSIENT COMPLETION FAILURE"
  end

  test "complete pre-schedules recovery independent of the dispatch worker", c do
    :sys.replace_state(Handbean.Agent.TranscriptRecovery, fn state ->
      if is_reference(state.report_retry_timer),
        do: Process.cancel_timer(state.report_retry_timer)

      %{state | report_round: nil, report_retry_timer: nil, report_retry_attempt: 0}
    end)

    {first_child, first_run, _first_reservation} = reserve_report(c, "Schedule safety check")

    assert {:ok, _receipt} =
             Collaboration.complete_delegation_report(
               first_child,
               first_run,
               "SCHEDULE THE INDEPENDENT CHECK",
               []
             )

    assert is_reference(await_report_retry_timer(100))
    assert_receive {:held, _, %{conversation_id: first_source_id}}, 2_000
    assert first_source_id == c.source

    {child_id, run_id, reservation} = reserve_report(c, "Persisted before worker start")

    assert {:ok, _available} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "content" => "RECOVER WITHOUT A WORKER CALLBACK",
               "report_status" => "available",
               "delivery_status" => "not_dispatched"
             })

    assert %{delivery: :confirmed} = await_handoff_delivery(child_id, run_id, 200)

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    assert Enum.count(parent_entries, &(&1["id"] == reservation.message_id)) == 1
  end

  test "a worker killed after durable claim remains unknown and is not replayed", c do
    {child_id, run_id, reservation} = reserve_report(c, "Kill after claim")
    test_pid = self()

    lock_holder =
      spawn(fn ->
        ConversationStore.with_model_selection_lock(c.source, fn ->
          send(test_pid, :target_admission_locked)

          receive do
            :release_target_admission -> :ok
          end
        end)
      end)

    assert_receive :target_admission_locked, 1_000
    before = Task.Supervisor.children(Handbean.AgentRunTaskSupervisor) |> MapSet.new()

    assert {:ok, _receipt} =
             Collaboration.complete_delegation_report(child_id, run_id, "CLAIM THEN KILL", [])

    assert %{delivery_status: "delivery_unknown"} =
             await_report_state(child_id, reservation.message_id, 100)

    worker = await_new_runtime_task(before, 100)
    worker_ref = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 1_000
    send(lock_holder, :release_target_admission)

    assert :ok = Handbean.Agent.TranscriptRecovery.run()
    refute_receive {:held, _, _}, 200

    assert %{delivery_status: "delivery_unknown"} =
             await_report_state(child_id, reservation.message_id, 10)

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    refute Enum.any?(parent_entries, &(&1["id"] == reservation.message_id))
  end

  test "suppression wins atomically against an available report before dispatch claim", c do
    {child_id, run_id, reservation} = reserve_report(c, "Cancel before dispatch claim")
    message = "REPORT MUST REMAIN SUPPRESSED"

    assert {:ok, _available} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "content" => message,
               "report_status" => "available",
               "delivery_status" => "not_dispatched"
             })

    assert {:ok, _suppressed} = Collaboration.suppress_delegation_report(child_id, run_id)

    assert {:error, :idempotency_conflict} =
             Collaboration.complete_delegation_report(child_id, run_id, message, [])

    assert {:ok, %{checked: 0, results: []}} = Handbean.Agent.Delegation.recover_reports()
    refute_receive {:held, _, _}, 100

    assert {:ok, suppressed} =
             Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
               child_id,
               reservation.message_id
             )

    assert suppressed["report_status"] == "suppressed"
    assert suppressed["delivery_status"] == "not_dispatched"
  end

  test "accepted report is not repeated and consumption remains a separate durable fact", c do
    {child_id, run_id, reservation} = reserve_report(c, "Accepted before source ack")

    assert {:ok, _claim} =
             Collaboration.complete_delegation_report(
               child_id,
               run_id,
               "REPORT ACCEPTED BY TARGET",
               []
             )

    assert_receive {:held, _, %{conversation_id: source_id}}, 2_000
    assert source_id == c.source

    # Model a host stop after Coordinator accepted the stable reservation but
    # before the source-side acknowledgement was durably projected.
    assert {:ok, _uncertain} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "delivery_status" => "delivery_unknown"
             })

    assert {:ok, %{checked: 0, results: []}} = Handbean.Agent.Delegation.recover_reports()
    refute_receive {:held, _, _}, 100

    assert {:ok, status} = Collaboration.delegation_report_status(child_id, run_id)
    assert status.delivery == :unknown
    assert status.receipt == :received
    assert status.consumption in [:pending, :consumed]

    if status.consumption == :pending do
      assert :ok =
               Handbean.Agent.TranscriptPersistence.handle_event(
                 c.source,
                 {:candidate_message_injected, %{message_ids: [reservation.message_id]}},
                 run_id: status.target_run_id
               )
    end

    assert {:ok, %{receipt: :received, consumption: :consumed} = consumed} =
             Collaboration.delegation_report_status(child_id, run_id)

    assert is_binary(consumed.consumed_run_id)

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    assert Enum.count(parent_entries, &(&1["id"] == reservation.message_id)) == 1
  end

  test "a full page of failed reports does not block a later recoverable report", c do
    run_ids = Enum.map(1..101, fn _ -> Ecto.UUID.generate() end)

    {:ok, child} =
      ConversationStore.create("ws",
        visibility: "internal",
        parent_conversation_id: c.source,
        parent_run_id: "source-run",
        parent_tool_call_id: "task-call",
        checkout_path: c.opts[:workspace_path],
        title: "Fair recovery child"
      )

    receipts =
      Enum.with_index(run_ids, 1)
      |> Enum.map(fn {run_id, index} ->
        {:ok, receipt} = Collaboration.reserve_delegation_report(child["id"], run_id, c.context)
        content = if index <= 100, do: String.duplicate("x", 8_001), else: "RECOVER ITEM 101"

        {:ok, _available} =
          ConversationTranscriptStore.update(child["id"], receipt.message_id, %{
            "content" => content,
            "report_status" => "available",
            "delivery_status" => "not_dispatched"
          })

        receipt
      end)

    assert :ok = Handbean.Agent.TranscriptRecovery.run()
    assert_receive {:held, _, %{conversation_id: source_id}}, 3_000
    assert source_id == c.source

    last_receipt = List.last(receipts)
    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    assert Enum.count(parent_entries, &(&1["id"] == last_receipt.message_id)) == 1

    assert Enum.count(
             Handbean.ConversationTranscriptStore.ConversationStore.undispatched_delegation_reports(),
             &(&1["content"] |> String.length() > 8_000)
           ) == 100
  end

  test "recovery suppresses a pre-start reservation when the durable parent run was cancelled",
       c do
    {child_id, _run_id, reservation} = reserve_report(c, "Parent cancelled before child start")

    assert :ok =
             ConversationStore.record_run_end(c.source, %{
               run_id: "source-run",
               status: "cancelled"
             })

    assert :ok = Handbean.Agent.TranscriptRecovery.run()
    refute_receive {:held, _, _}, 200

    assert {:ok, suppressed} =
             Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
               child_id,
               reservation.message_id
             )

    assert suppressed["report_status"] == "suppressed"
  end

  test "recovery suppresses an available report when the durable parent run was cancelled", c do
    {child_id, _run_id, reservation} =
      reserve_report(c, "Parent cancelled after report persisted")

    assert {:ok, _available} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "content" => "AVAILABLE BUT CANCELLED",
               "report_status" => "available",
               "delivery_status" => "not_dispatched"
             })

    assert :ok =
             ConversationStore.record_run_end(c.source, %{
               run_id: "source-run",
               status: "cancelled"
             })

    assert :ok = Handbean.Agent.TranscriptRecovery.run()
    refute_receive {:held, _, _}, 200

    assert {:ok, suppressed} =
             Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
               child_id,
               reservation.message_id
             )

    assert suppressed["report_status"] == "suppressed"
    assert suppressed["delivery_status"] == "not_dispatched"
  end

  test "failed report recovery schedules a bounded automatic follow-up round", c do
    :sys.replace_state(Handbean.Agent.TranscriptRecovery, fn state ->
      if is_reference(state.report_retry_timer),
        do: Process.cancel_timer(state.report_retry_timer)

      %{state | report_round: nil, report_retry_timer: nil, report_retry_attempt: 0}
    end)

    {child_id, _run_id, reservation} = reserve_report(c, "Retry report recovery")

    assert {:ok, _invalid} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "content" => String.duplicate("x", 8_001),
               "report_status" => "available",
               "delivery_status" => "not_dispatched"
             })

    assert :ok = Handbean.Agent.TranscriptRecovery.run()
    state = :sys.get_state(Handbean.Agent.TranscriptRecovery)
    assert is_reference(state.report_retry_timer)
    assert state.report_retry_attempt > 0

    send(Handbean.Agent.TranscriptRecovery, {:transcript_retry_persisted, "missing-conversation"})
    :sys.get_state(Handbean.Agent.TranscriptRecovery)
    coalesced = :sys.get_state(Handbean.Agent.TranscriptRecovery)
    assert coalesced.report_retry_timer == state.report_retry_timer

    assert {:ok, _fixed} =
             ConversationTranscriptStore.update(child_id, reservation.message_id, %{
               "content" => "RECOVERED ON AUTOMATIC ROUND"
             })

    assert_receive {:held, _, %{conversation_id: source_id}}, 2_000
    assert source_id == c.source
  end

  test "claim failure after complete schedules automatic retry without replaying unknown", c do
    :sys.replace_state(Handbean.Agent.TranscriptRecovery, fn state ->
      if is_reference(state.report_retry_timer),
        do: Process.cancel_timer(state.report_retry_timer)

      %{state | report_round: nil, report_retry_timer: nil, report_retry_attempt: 0}
    end)

    child_run_id = Ecto.UUID.generate()

    {:ok, child} =
      ConversationStore.create("ws",
        visibility: "internal",
        parent_conversation_id: c.source,
        parent_run_id: "late-parent-run",
        parent_tool_call_id: "late-parent-task",
        checkout_path: c.opts[:workspace_path],
        title: "Late parent status child"
      )

    assert {:ok, reservation} =
             Collaboration.reserve_delegation_report(child["id"], child_run_id)

    assert {:ok, _receipt} =
             Collaboration.complete_delegation_report(
               child["id"],
               child_run_id,
               "RETRY AFTER PARENT STATUS RECOVERS",
               []
             )

    timer = await_report_retry_timer(100)
    assert is_reference(timer)

    assert {:ok, entry} =
             Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
               child["id"],
               reservation.message_id
             )

    assert entry["delivery_status"] == "not_dispatched"

    assert :ok =
             ConversationStore.record_run_start(c.source, %{
               run_id: "late-parent-run",
               model: "fake/fake-model"
             })

    assert_receive {:held, _, %{conversation_id: source_id}}, 2_000
    assert source_id == c.source

    assert %{delivery: :confirmed} = await_handoff_delivery(child["id"], child_run_id, 100)
  end

  test "cancelled execution without a durable suppression intent still recovers its report", c do
    {child_id, run_id, reservation} = reserve_report(c, "Timed out before report preparation")

    assert :ok =
             ConversationStore.record_run_start(child_id, %{
               run_id: run_id,
               model: "fake/fake-model"
             })

    {:ok, _} =
      ConversationTranscriptStore.append(child_id, %{
        "id" => "timeout-final",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "direction" => "outbound",
        "run_id" => run_id,
        "phase" => "final",
        "status" => "completed",
        "content" => "TIMEOUT REPORT MUST SURVIVE"
      })

    assert :ok =
             ConversationStore.record_run_end(child_id, %{
               run_id: run_id,
               status: "cancelled"
             })

    assert :ok = Handbean.Agent.TranscriptRecovery.run()
    assert_receive {:held, _, %{conversation_id: source_id}}, 2_000
    assert source_id == c.source

    {:ok, parent_entries} = ConversationTranscriptStore.list(c.source)
    inbound = Enum.find(parent_entries, &(&1["id"] == reservation.message_id))
    assert inbound["content"] =~ "TIMEOUT REPORT MUST SURVIVE"
  end

  test "archived parent keeps a report queryable without automatic wake", c do
    {child_id, run_id, reservation} = reserve_report(c, "Archived parent")
    test_pid = self()

    lock_holder =
      spawn(fn ->
        ConversationStore.with_model_selection_lock(c.source, fn ->
          send(test_pid, :archive_lock_held)
          receive do: (:release_archive_lock -> :ok)
        end)
      end)

    assert_receive :archive_lock_held, 1_000
    archive_task = Task.async(fn -> ConversationStore.archive(c.source) end)
    assert Task.yield(archive_task, 100) == nil
    send(lock_holder, :release_archive_lock)
    assert {:ok, _archived} = Task.await(archive_task, 2_000)

    automatic_opts =
      Keyword.put(c.opts, :origin, %{
        "automatic_report" => true,
        "purpose" => "notification"
      })

    assert {:error, :target_unavailable} =
             Handbean.Agent.Coordinator.add_message(
               c.source,
               "AUTOMATIC REPORT MUST NOT ENTER ADMISSION",
               automatic_opts
             )

    assert {:ok, _receipt} =
             Collaboration.complete_delegation_report(child_id, run_id, "ARCHIVED RESULT", [])

    refute_receive {:held, _, _}, 200

    assert {:ok, entry} =
             Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
               child_id,
               reservation.message_id
             )

    assert entry["content"] == "ARCHIVED RESULT"
    assert entry["report_status"] == "available"
    assert entry["delivery_status"] == "target_unavailable"
  end

  test "an unavailable report peer does not delay the source conversation's next run", c do
    assert {:ok, receipt} =
             Collaboration.send_message(
               %{
                 "conversation" => c.target,
                 "message" => "Finish despite unavailable peer",
                 "request_id" => "unavailable-report-peer"
               },
               c.context
             )

    assert_receive {:held, provider, _config}, 2_000
    assert {:ok, status} = Handbean.Agent.Runner.status(receipt.conversation)
    supervisor_ref = Process.monitor(status.run_supervisor)
    assert {:ok, _} = ConversationStore.update_meta(c.source, visibility: "internal")
    send(provider, :release)
    assert_receive {:DOWN, ^supervisor_ref, :process, _, _}, 1_000

    assert {:ok, %{action: :started}} =
             Handbean.Agent.Coordinator.add_message(c.target, "next run", c.opts)

    assert_receive {:held, _, _}, 2_000
  end

  test "timeout report reaches its peer only after the old source run exits", c do
    assert {:ok, request} =
             Collaboration.send_message(
               %{
                 "conversation" => c.target,
                 "message" => "Timeout ordering task",
                 "request_id" => "timeout-ordering"
               },
               c.context
             )

    assert_receive {:held, _, _}, 2_000
    {:ok, status} = Handbean.Agent.Runner.status(c.target)
    old_run_id = status.run_id
    supervisor_ref = Process.monitor(status.run_supervisor)

    # The timer message is the narrowest available test entry point for timeout.
    state = :sys.get_state(status.run_pid)
    send(status.run_pid, {:run_inactivity, state.deadline})

    assert_receive {:held, _, %{conversation_id: conversation_id}}, 2_000
    assert conversation_id == c.source
    assert_receive {:DOWN, ^supervisor_ref, :process, _, _}, 0
    assert {:ok, %{running?: false}} = Handbean.Agent.Coordinator.status(c.target)

    assert {:ok, %{delivery: "started"}} =
             Collaboration.send_message(
               %{
                 "conversation" => c.target,
                 "message" => "Immediate follow-up",
                 "request_id" => "after-timeout",
                 "handoff_id" => request.handoff_id,
                 "purpose" => "request"
               },
               c.context
             )

    assert {:ok, %{run_id: new_run_id, running?: true}} =
             Handbean.Agent.Coordinator.status(c.target)

    assert new_run_id != old_run_id
    assert_receive {:held, _, %{conversation_id: target_id}}, 2_000
    assert target_id == c.target
  end

  test "cancel, timeout and abnormal stop report sanitized status without duplicate task reports",
       c do
    {:ok, timeout_target} = ConversationStore.create("ws", selected_model: "fake/fake-model")
    {:ok, error_target} = ConversationStore.create("ws", selected_model: "fake/fake-model")

    receipts =
      for {target, key} <- [
            {c.target, "cancel-terminal"},
            {timeout_target["id"], "timeout-terminal"},
            {error_target["id"], "error-terminal"}
          ],
          into: %{} do
        {:ok, receipt} =
          Collaboration.send_message(
            %{"conversation" => target, "message" => "terminal task", "request_id" => key},
            c.context
          )

        assert_receive {:held, _, _}, 2_000
        {:ok, status} = Handbean.Agent.Runner.status(target)
        {key, {receipt, status}}
      end

    cancel_id = c.target
    timeout_id = timeout_target["id"]
    error_id = error_target["id"]
    :ok = Phoenix.PubSub.subscribe(Handbean.PubSub, "conversation:updated")

    {cancel_receipt, cancel_status} = receipts["cancel-terminal"]
    cancel_context = %{c.context | conversation_id: c.target, run_id: cancel_status.run_id}

    assert {:ok, _result} =
             Collaboration.send_message(
               %{
                 "conversation" => c.source,
                 "message" => "Result sent before cancellation",
                 "request_id" => "before-cancel-result",
                 "handoff_id" => cancel_receipt.handoff_id,
                 "purpose" => "result"
               },
               cancel_context
             )

    assert_receive {:held, _, _}, 2_000
    cancel_ref = Process.monitor(cancel_status.run_pid)
    assert :ok = Handbean.Agent.Coordinator.cancel(c.target)
    assert_receive {:DOWN, ^cancel_ref, :process, _, _}, 2_000
    assert_receive {:conversation_updated, ^cancel_id}, 2_000

    {_timeout_receipt, timeout_status} = receipts["timeout-terminal"]
    timeout_state = :sys.get_state(timeout_status.run_pid)
    timeout_ref = Process.monitor(timeout_status.run_pid)
    send(timeout_status.run_pid, {:run_inactivity, timeout_state.deadline})
    assert_receive {:DOWN, ^timeout_ref, :process, _, _}, 2_000
    assert_receive {:conversation_updated, ^timeout_id}, 2_000

    {_error_receipt, error_status} = receipts["error-terminal"]
    error_ref = Process.monitor(error_status.run_pid)
    send(error_status.run_pid, {:EXIT, self(), {:secret_provider_error, "do not forward"}})
    assert_receive {:DOWN, ^error_ref, :process, _, _}, 2_000
    assert_receive {:conversation_updated, ^error_id}, 2_000
    {:ok, source_entries} = ConversationTranscriptStore.list(c.source)

    reports =
      Enum.filter(source_entries, &(get_in(&1, ["origin", "automatic_report"]) == true))

    assert length(reports) == 3
    assert Enum.all?(reports, &(get_in(&1, ["origin", "purpose"]) == "notification"))
    assert Enum.any?(reports, &(&1["content"] =~ "cancelled"))
    assert Enum.any?(reports, &(&1["content"] =~ "timeout"))
    assert Enum.any?(reports, &(&1["content"] =~ "error"))
    refute Enum.any?(reports, &(&1["content"] =~ "secret_provider_error"))
  end

  test "one remaining request does not receive unpartitioned final text from a mixed run", c do
    {:ok, peer_b} = ConversationStore.create("ws", selected_model: "fake/fake-model")
    peer_b_context = %{c.context | conversation_id: peer_b["id"], run_id: "peer-b-run"}

    {:ok, from_a} =
      Collaboration.send_message(
        %{"conversation" => c.target, "message" => "A task", "request_id" => "mixed-a"},
        c.context
      )

    assert_receive {:held, _, _}, 2_000
    {:ok, target_status} = Handbean.Agent.Runner.status(c.target)

    {:ok, from_b} =
      Collaboration.send_message(
        %{"conversation" => c.target, "message" => "B task", "request_id" => "mixed-b"},
        peer_b_context
      )

    :ok =
      Handbean.Agent.TranscriptPersistence.handle_event(
        c.target,
        {:candidate_message_injected, %{message_ids: [from_b.message_id]}},
        run_id: target_status.run_id
      )

    {:ok, _} =
      ConversationTranscriptStore.append(c.target, %{
        "id" => "ordinary-user-steer",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "direction" => "inbound",
        "content" => "ordinary user input",
        "consumption" => "consumed",
        "consumed_run_id" => target_status.run_id
      })

    {:ok, _} =
      ConversationTranscriptStore.append(c.target, %{
        "id" => "mixed-final",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "direction" => "outbound",
        "run_id" => target_status.run_id,
        "phase" => "final",
        "status" => "completed",
        "content" => "PRIVATE UNPARTITIONED FINAL"
      })

    target_context = %{c.context | conversation_id: c.target, run_id: target_status.run_id}

    assert {:ok, _} =
             Collaboration.send_message(
               %{
                 "conversation" => c.source,
                 "message" => "A result",
                 "request_id" => "mixed-a-result",
                 "handoff_id" => from_a.handoff_id,
                 "purpose" => "result"
               },
               target_context
             )

    assert_receive {:held, _, _}, 2_000

    assert :ok =
             Collaboration.completed(c.target, %{status: :completed},
               run_id: target_status.run_id,
               workspace_path: c.context.conversation_run_opts[:workspace_path]
             )

    {:ok, target_entries} = ConversationTranscriptStore.list(c.target)

    [report] =
      Enum.filter(target_entries, fn entry ->
        entry["automatic_report"] == true and entry["handoff_id"] == from_b.handoff_id
      end)

    assert report["content"] =~ "mixed inputs"
    refute report["content"] =~ "PRIVATE UNPARTITIONED FINAL"
  end

  defp await_report_retry_timer(0), do: flunk("report retry timer was not scheduled")

  defp await_report_retry_timer(attempts) do
    case :sys.get_state(Handbean.Agent.TranscriptRecovery).report_retry_timer do
      timer when is_reference(timer) ->
        timer

      nil ->
        receive do
        after
          10 -> await_report_retry_timer(attempts - 1)
        end
    end
  end

  defp await_handoff_delivery(_child_id, _run_id, 0),
    do: flunk("report delivery did not settle")

  defp await_handoff_delivery(child_id, run_id, attempts) do
    case Collaboration.delegation_report_status(child_id, run_id) do
      {:ok, %{delivery: :confirmed} = status} ->
        status

      _other ->
        receive do
        after
          10 -> await_handoff_delivery(child_id, run_id, attempts - 1)
        end
    end
  end

  defp await_report_state(_child_id, _entry_id, 0), do: flunk("report state did not settle")

  defp await_report_state(child_id, entry_id, attempts) do
    {:ok, entry} =
      Handbean.ConversationTranscriptStore.ConversationStore.delegation_report_entry(
        child_id,
        entry_id
      )

    if entry["delivery_status"] == "delivery_unknown" do
      %{delivery_status: entry["delivery_status"]}
    else
      receive do
      after
        10 -> await_report_state(child_id, entry_id, attempts - 1)
      end
    end
  end

  defp await_new_runtime_task(_before, 0), do: flunk("dispatch worker did not start")

  defp await_new_runtime_task(before, attempts) do
    case Enum.find(
           Task.Supervisor.children(Handbean.AgentRunTaskSupervisor),
           &(not MapSet.member?(before, &1))
         ) do
      nil ->
        receive do
        after
          10 -> await_new_runtime_task(before, attempts - 1)
        end

      pid ->
        pid
    end
  end

  defp reserve_report(c, title) do
    run_id = Ecto.UUID.generate()

    {:ok, child} =
      ConversationStore.create("ws",
        visibility: "internal",
        parent_conversation_id: c.source,
        parent_run_id: "source-run",
        parent_tool_call_id: "task-call",
        checkout_path: c.opts[:workspace_path],
        title: title
      )

    {:ok, reservation} =
      Collaboration.reserve_delegation_report(child["id"], run_id, c.context)

    assert {:ok, %{"id" => child_id}} = ConversationStore.get_summary(child["id"])
    assert child_id == child["id"]

    {child["id"], run_id, reservation}
  end
end

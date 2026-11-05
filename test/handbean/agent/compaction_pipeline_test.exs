defmodule Handbean.Agent.CompactionPipelineTest do
  use Handbean.DataCase, async: false

  alias Handbean.Agent.{CompactionCheckpoint, Compactor, Coordinator, Message}
  alias Handbean.Agent.CoordinatorTestSupport
  alias Handbean.Attachments.History
  alias Handbean.Tool.Builtin.Write

  @midrun_constraint "PINNED-CORRECTION: write pipeline-output.txt and preserve this exact constraint"
  @continuation "Continue after checking the write result."
  @write_tool_id "pipeline-write"

  setup context do
    CoordinatorTestSupport.setup_coordinator(context)
  end

  defmodule PipelineProvider do
    @moduledoc false
    @behaviour Handbean.Agent.Provider

    alias Handbean.Agent.{Compactor, Message}

    @impl true
    def complete(messages, _tool_defs, config) do
      notify = Map.fetch!(config, :notify)

      cond do
        config[:system_prompt] == Compactor.summary_prompts().system ->
          send(notify, {:pipeline_summary_request, messages})

          response(
            "The correction was irrelevant. The requested write failed and no file was changed.",
            1_000,
            "pipeline-summary"
          )

        config[:phase] == :recovery ->
          send(notify, {:pipeline_recovery_request, messages})
          response("Recovered checkpoint context.", 1_000, "pipeline-recovery")

        execution_facts_present?(messages) ->
          send(notify, {:pipeline_post_compaction_request, messages})
          response("Primary run completed.", 12_000, "pipeline-primary-final")

        tool_result_present?(messages) ->
          send(notify, {:pipeline_post_tool_waiting, self()})

          receive do
            :release_post_tool ->
              response(
                "Verification narrative: " <> String.duplicate("v", 32_000),
                12_000,
                "pipeline-post-tool"
              )
          after
            5_000 ->
              {:error, :post_tool_release_timeout}
          end

        messages_text(messages) =~ "PINNED-CORRECTION" ->
          write_call = %{
            type: "tool_use",
            id: "pipeline-write",
            name: "write",
            input: %{
              "file_path" => "pipeline-output.txt",
              "content" => Map.fetch!(config, :write_content)
            }
          }

          mixed_write =
            Message.assistant_blocks([
              %{type: "responses_reasoning", item: %{"type" => "reasoning", "id" => "reason-1"}},
              %{type: "text", text: "Preparing the corrected write."},
              write_call
            ])

          {:ok,
           %{
             stop_reason: :tool_use,
             messages: [mixed_write],
             usage: %{input_tokens: 8_000, output_tokens: 100},
             response_metadata: %{id: "pipeline-write-request", model: "fake-model"}
           }}

        true ->
          send(notify, {:pipeline_initial_waiting, self()})

          receive do
            :release_initial ->
              response(
                "Initial step completed; waiting for corrections.",
                6_000,
                "pipeline-initial"
              )
          after
            5_000 ->
              {:error, :initial_release_timeout}
          end
      end
    end

    @impl true
    def stream(messages, tool_defs, config, _on_chunk), do: complete(messages, tool_defs, config)

    defp response(content, input_tokens, id) do
      {:ok,
       %{
         stop_reason: :end_turn,
         messages: [Message.assistant(content)],
         usage: %{input_tokens: input_tokens, output_tokens: 100},
         response_metadata: %{id: id, model: "fake-model"}
       }}
    end

    defp execution_facts_present?(messages) do
      messages_text(messages) =~ "Structured execution facts for supported tools"
    end

    defp tool_result_present?(messages) do
      Enum.any?(messages, &match?(%Message{role: :tool_result}, &1))
    end

    defp messages_text(messages) do
      Enum.map_join(messages, "\n", fn message -> Message.text(message) || "" end)
    end
  end

  test "Coordinator steer and real write survive production compaction and History recovery" do
    workspace = CoordinatorTestSupport.tmp_no_policy_workspace()
    assert :ok = Handbean.WorkspaceSettings.update_builtin_memory_enabled(workspace, false)

    conversation_id = "compaction-pipeline-#{System.unique_integer([:positive])}"
    steer_id = "pipeline-steer-#{System.unique_integer([:positive])}"
    continuation_id = "pipeline-continuation-#{System.unique_integer([:positive])}"
    write_content = String.duplicate("durable pipeline payload\n", 800)

    assert {:ok, _conversation} =
             Handbean.ConversationStore.create("default", id: conversation_id)

    assert {:ok, _metadata} =
             Handbean.Permissions.ConversationMode.update(conversation_id, :yolo, source: :test)

    primary_opts =
      run_opts(workspace, %{
        notify: self(),
        phase: :primary,
        write_content: write_content
      })

    assert {:ok, %{action: :started, run_id: run_id}} =
             Coordinator.add_message(
               conversation_id,
               "Start the production compaction pipeline.",
               Keyword.put(primary_opts, :message_id, "pipeline-root")
             )

    assert {:ok, %{run_supervisor: primary_run_supervisor}} =
             Coordinator.status(conversation_id)

    assert_receive {:pipeline_initial_waiting, initial_provider}, 5_000

    assert {:ok, %{action: :enqueued, run_id: ^run_id}} =
             Coordinator.add_message(
               conversation_id,
               @midrun_constraint,
               primary_opts
               |> Keyword.put(:deliver_as, :steer)
               |> Keyword.put(:message_id, steer_id)
             )

    send(initial_provider, :release_initial)

    assert_receive {:pipeline_post_tool_waiting, post_tool_provider}, 5_000
    assert File.read!(Path.join(workspace, "pipeline-output.txt")) == write_content

    assert {:ok, %{action: :enqueued, run_id: ^run_id}} =
             Coordinator.add_message(
               conversation_id,
               @continuation,
               primary_opts
               |> Keyword.put(:deliver_as, :steer)
               |> Keyword.put(:message_id, continuation_id)
             )

    send(post_tool_provider, :release_post_tool)

    assert_receive {:pipeline_summary_request, summary_messages}, 5_000
    assert Enum.any?(summary_messages, &(Message.text(&1) =~ @midrun_constraint))

    assert_receive {:pipeline_post_compaction_request, online_messages}, 5_000
    assert capsule_text(online_messages, "Current-run task inputs") =~ @midrun_constraint

    online_facts = capsule_text(online_messages, "Structured execution facts")
    assert online_facts =~ "tool=\"write\""
    assert online_facts =~ "status=\"completed\""
    assert online_facts =~ "side_effect=\"committed\""

    await_run_end(conversation_id)
    await_process_exit(primary_run_supervisor)
    CoordinatorTestSupport.drain_runtime_tasks()

    assert {:ok, entries} = Handbean.ConversationTranscriptStore.list(conversation_id)

    checkpoint =
      Enum.find(entries, fn entry ->
        entry["content_type"] == "model_compaction" and entry["version"] == 2
      end)

    assert is_map(checkpoint)
    assert CompactionCheckpoint.valid?(checkpoint, entries)
    assert checkpoint["run_id"] == run_id
    assert checkpoint["summary"] =~ "write failed"
    refute checkpoint["summary"] =~ @midrun_constraint

    assert [pinned] = checkpoint["pinned_inputs"]
    assert pinned["entry_id"] == steer_id
    assert pinned["content"] == @midrun_constraint

    steer_entry = Enum.find(entries, &(&1["id"] == steer_id))
    assert steer_entry["consumption"] == "consumed"
    assert steer_entry["consumed_run_id"] == run_id

    mixed_text_entry =
      Enum.find(entries, fn entry ->
        entry["content_type"] == "assistant_msg" and
          entry["content"] == "Preparing the corrected write."
      end)

    assert mixed_text_entry["status"] == "completed"
    assert mixed_text_entry["run_id"] == run_id

    tool_entry = Enum.find(entries, &(&1["tool_use_id"] == @write_tool_id))
    assert tool_entry["tool_name"] == "write"
    assert tool_entry["tool_status"] == "done"
    assert tool_entry["details"]["status"] == "succeeded"
    assert tool_entry["details"]["side_effect"] == "committed"

    assert [fact] = checkpoint["execution_facts"]
    assert fact["entry_id"] == tool_entry["id"]
    assert fact["tool_use_id"] == @write_tool_id
    assert fact["tool"] == "write"
    assert fact["call_status"] == "completed"
    assert fact["status"] == "completed"
    assert fact["side_effect"] == "committed"
    assert String.ends_with?(fact["path"], "pipeline-output.txt")

    restored = History.to_messages(entries, workspace, conversation_id)
    assert capsule_text(restored, "Historical task inputs consumed by run #{run_id}") =~ steer_id
    assert capsule_text(restored, "Structured execution facts") =~ tool_entry["id"]

    recovery_opts =
      run_opts(workspace, %{
        notify: self(),
        phase: :recovery,
        write_content: write_content
      })
      |> Keyword.put(:max_tokens, 100_000)
      |> Keyword.put(:compaction, reserve_tokens: 10_000, keep_recent_tokens: 1_000)

    assert {:ok, %{action: :started, run_id: recovery_run_id}} =
             Coordinator.add_message(
               conversation_id,
               "Inspect the restored checkpoint.",
               Keyword.put(recovery_opts, :message_id, "pipeline-recovery-user")
             )

    assert {:ok, %{run_supervisor: recovery_run_supervisor}} =
             Coordinator.status(conversation_id)

    refute recovery_run_id == run_id
    assert_receive {:pipeline_recovery_request, recovery_messages}, 5_000

    recovered_pins =
      capsule_text(recovery_messages, "Historical task inputs consumed by run #{run_id}")

    assert recovered_pins =~ @midrun_constraint
    assert recovered_pins =~ "transcript_entry=#{steer_id}"

    recovered_facts = capsule_text(recovery_messages, "Structured execution facts")
    assert recovered_facts =~ "transcript_entry=#{tool_entry["id"]}"
    assert recovered_facts =~ "call_status=\"completed\""
    assert recovered_facts =~ "status=\"completed\""
    assert recovered_facts =~ "side_effect=\"committed\""
    assert recovered_facts =~ "pipeline-output.txt"

    recovered_summary = capsule_text(recovery_messages, Compactor.summary_prefix())
    assert recovered_summary =~ "write failed"
    refute recovered_summary =~ @midrun_constraint

    await_run_end(conversation_id)
    await_process_exit(recovery_run_supervisor)
    CoordinatorTestSupport.drain_runtime_tasks()
    CoordinatorTestSupport.sync_runtime_observers()
  end

  defp run_opts(workspace, provider_config) do
    [
      workspace_path: workspace,
      working_directory: workspace,
      model: "fake-model",
      provider: PipelineProvider,
      provider_config: provider_config,
      tools: [Write],
      allowed_tools: ["write"],
      source: :cli,
      streaming: false,
      max_turns: 6,
      max_tokens: 30_000,
      compaction: [reserve_tokens: 15_000, keep_recent_tokens: 100]
    ]
  end

  defp capsule_text(messages, marker) do
    messages
    |> Enum.find_value(fn message ->
      text = Message.text(message) || ""
      if text =~ marker, do: text
    end)
    |> case do
      nil -> flunk("expected provider message containing #{inspect(marker)}")
      text -> text
    end
  end

  defp await_process_exit(pid) when is_pid(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      5_000 ->
        Process.demonitor(ref, [:flush])
        flunk("expected run supervisor #{inspect(pid)} to exit")
    end
  end

  defp await_run_end(conversation_id) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    do_await_run_end(conversation_id, deadline)
  end

  defp do_await_run_end(conversation_id, deadline) do
    %{events: events} = Handbean.PubSub.Session.snapshot(conversation_id)

    if Enum.any?(events, &match?(%{kind: :run_end}, &1)) do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("expected run_end event for #{conversation_id}")
      else
        Process.sleep(10)
        do_await_run_end(conversation_id, deadline)
      end
    end
  end
end

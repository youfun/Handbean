defmodule Handbean.RemoteCITest do
  use Handbean.DataCase, async: false

  alias Handbean.ConversationStore
  alias Handbean.ConversationTranscriptStore
  alias Handbean.RemoteCI
  alias Handbean.RemoteCI.{Facts, GitHub}
  alias Handbean.WorkspaceStore

  @secret "remote-ci-test-secret-value"
  @sha String.duplicate("a", 40)

  setup do
    previous_config = Application.get_env(:handbean, :remote_ci_github)
    previous_workspaces = System.get_env("HANDBEAN_WORKSPACES_FILE")
    root = Path.join(System.tmp_dir!(), "remote-ci-#{Ecto.UUID.generate()}")
    workspaces = Path.join(root, "workspaces.json")
    workspace_path = Path.join(root, "workspace")
    File.mkdir_p!(workspace_path)
    System.put_env("HANDBEAN_WORKSPACES_FILE", workspaces)
    Application.put_env(:handbean, :remote_ci_github, webhook_secret: @secret)

    {:ok, workspace} = WorkspaceStore.add(workspace_path, name: "Remote CI")

    {:ok, conversation} =
      ConversationStore.create(workspace["id"], checkout_path: workspace_path)

    context = %{
      conversation_id: conversation["id"],
      workspace_id: workspace["id"],
      run_id: "registering-run",
      tool_call_id: "registering-tool",
      source: :live_view
    }

    on_exit(fn ->
      if Process.whereis(Handbean.RemoteCI.Dispatcher), do: Handbean.RemoteCI.Dispatcher.sync()

      if previous_config,
        do: Application.put_env(:handbean, :remote_ci_github, previous_config),
        else: Application.delete_env(:handbean, :remote_ci_github)

      if previous_workspaces,
        do: System.put_env("HANDBEAN_WORKSPACES_FILE", previous_workspaces),
        else: System.delete_env("HANDBEAN_WORKSPACES_FILE")

      File.rm_rf(root)
    end)

    %{conversation: conversation["id"], context: context}
  end

  test "registers one exact durable wait and retries idempotently", %{context: context} do
    assert {:ok, first} = RemoteCI.register(registration(), context)
    assert first.status == :waiting
    assert first.webhook_path == GitHub.endpoint_path()
    refute Map.has_key?(first, :secret)

    assert {:ok, second} = RemoteCI.register(registration(), context)
    assert second.wait_id == first.wait_id

    assert {:ok, entries} = Facts.list(context.conversation_id)
    assert Enum.count(entries, &(&1["remote_ci"]["kind"] == "registered")) == 1
  end

  test "an authenticated duplicate result writes one fact and cannot wake twice", %{
    context: context
  } do
    {:ok, wait} = RemoteCI.register(registration(), context)
    result = result("delivery-one")

    assert {:ok, %{matched: 1}} = RemoteCI.receive_github(result)
    assert {:ok, %{matched: 0}} = RemoteCI.receive_github(result)
    assert {:ok, status} = RemoteCI.status(wait.wait_id, context)
    assert status.status == :completed_pending_delivery
    assert status.conclusion == "success"

    assert {:ok, entries} = Facts.list(context.conversation_id)
    assert Enum.count(entries, &(&1["remote_ci"]["kind"] == "result_received")) == 1
  end

  test "cancellation wins over a late authenticated completion", %{context: context} do
    {:ok, wait} = RemoteCI.register(registration(), context)
    assert {:ok, %{status: :cancelled}} = RemoteCI.cancel(wait.wait_id, context)
    assert {:ok, %{matched: 0}} = RemoteCI.receive_github(result("late-delivery"))
    assert {:ok, %{status: :cancelled}} = RemoteCI.status(wait.wait_id, context)

    assert {:ok, entries} = Facts.list(context.conversation_id)
    refute Enum.any?(entries, &(&1["remote_ci"]["kind"] == "result_received"))
  end

  test "completion and cancellation serialize to one first terminal outcome", %{context: context} do
    {:ok, wait} = RemoteCI.register(registration(), context)

    cancel = Task.async(fn -> RemoteCI.cancel(wait.wait_id, context) end)
    complete = Task.async(fn -> RemoteCI.receive_github(result("racing-delivery")) end)
    _ = Task.await(cancel)
    _ = Task.await(complete)

    {:ok, folded} = Facts.wait(context.conversation_id, wait.wait_id)
    assert folded.terminal in [:cancelled, :result_received]

    {:ok, facts} = Facts.list(context.conversation_id)

    terminals =
      Enum.filter(facts, &(&1["remote_ci"]["kind"] in ["cancelled", "result_received"]))

    assert length(terminals) == 1
  end

  test "foreign workspace context cannot inspect or cancel a wait", %{context: context} do
    {:ok, wait} = RemoteCI.register(registration(), context)
    foreign = %{context | workspace_id: "other-workspace"}

    assert {:error, :not_accessible} = RemoteCI.status(wait.wait_id, foreign)
    assert {:error, :not_accessible} = RemoteCI.cancel(wait.wait_id, foreign)
  end

  test "delivery status is derived from the stable inbound transcript entry", %{context: context} do
    {:ok, wait} = RemoteCI.register(registration(), context)
    {:ok, _} = RemoteCI.receive_github(result("consumption-delivery"))
    inbound_id = "remote-ci-inbound-#{wait.wait_id}"

    assert {:ok, _entry} =
             ConversationTranscriptStore.append(context.conversation_id, %{
               "id" => inbound_id,
               "content_type" => "user_msg",
               "message_type" => "user",
               "role" => "user",
               "direction" => "inbound",
               "content" => "remote CI continuation",
               "consumption" => "pending",
               "run_id" => "admitted-run"
             })

    assert {:ok, pending} = RemoteCI.status(wait.wait_id, context)
    assert pending.status == :accepted_pending
    assert pending.target_run_id == "admitted-run"
    assert is_nil(pending.consumed_run_id)

    assert {:ok, _entry} =
             ConversationTranscriptStore.update(
               context.conversation_id,
               inbound_id,
               %{"consumption" => "consumed", "consumed_run_id" => "consumer-run"}
             )

    assert {:ok, consumed} = RemoteCI.status(wait.wait_id, context)
    assert consumed.status == :consumed
    assert consumed.consumed_run_id == "consumer-run"

    {:ok, facts} = Facts.list(context.conversation_id)
    refute Enum.any?(facts, &(&1["remote_ci"]["kind"] == "result_consumed"))
  end

  test "fact entries are excluded from model history", %{context: context} do
    {:ok, _wait} = RemoteCI.register(registration(), context)
    {:ok, entries} = ConversationTranscriptStore.list(context.conversation_id)

    assert [] ==
             Handbean.Attachments.History.to_messages(
               entries,
               nil,
               context.conversation_id
             )
  end

  test "fact entries are excluded from the user-facing paged timeline", %{context: context} do
    {:ok, _wait} = RemoteCI.register(registration(), context)

    assert {:ok, _entry} =
             ConversationTranscriptStore.append(context.conversation_id, %{
               "id" => "visible-user-entry",
               "content_type" => "user_msg",
               "message_type" => "user",
               "role" => "user",
               "direction" => "inbound",
               "status" => "final",
               "content" => "visible"
             })

    {entries, _before, _has_more?} =
      HandbeanWeb.WorkspaceLive.ConversationState.History.load_transcript_page(
        context.conversation_id,
        []
      )

    assert Enum.map(entries, & &1["id"]) == ["visible-user-entry"]
  end

  test "result scanning uses stable bounded pages without omitting the final page", %{
    context: context
  } do
    waits =
      for number <- 1..55 do
        wait =
          registration_wait(context, "paged-#{number}")

        assert {:ok, _entry} = Facts.append_registered(context.conversation_id, wait)

        assert {:ok, _entry} =
                 Facts.append_result(
                   context.conversation_id,
                   wait.wait_id,
                   result("page-#{number}")
                 )

        wait
      end

    through_id = Facts.result_high_watermark()
    scanned = collect_result_pages(0, through_id, 17, [])

    assert Enum.map(scanned, & &1.wait.wait_id) |> MapSet.new() ==
             Enum.map(waits, & &1.wait_id) |> MapSet.new()

    late = registration_wait(context, "after-high-watermark")
    assert {:ok, _entry} = Facts.append_registered(context.conversation_id, late)

    assert {:ok, _entry} =
             Facts.append_result(context.conversation_id, late.wait_id, result("late-page"))

    refute late.wait_id in Enum.map(scanned, & &1.wait.wait_id)

    assert late.wait_id in Enum.map(
             collect_result_pages(through_id, Facts.result_high_watermark(), 17, []),
             & &1.wait.wait_id
           )
  end

  test "registration recovery lookup uses the conversation-entry unique index" do
    query =
      Facts.registration_lookup_query([
        {"conversation-a", "remote-ci-wait-a"},
        {"conversation-b", "remote-ci-wait-b"}
      ])

    {sql, params} = Ecto.Adapters.SQL.to_sql(:all, Handbean.Repo, query)
    plan = Handbean.Repo.query!("EXPLAIN QUERY PLAN " <> sql, params)
    details = Enum.map(plan.rows, &List.last/1)

    assert Enum.any?(details, fn detail ->
             detail =~ "conversation_entries_conversation_id_entry_id_index"
           end)

    refute Enum.any?(details, &(&1 == "SCAN c0"))
  end

  defp registration_wait(context, wait_id) do
    %{
      wait_id: wait_id,
      conversation_id: context.conversation_id,
      workspace_id: context.workspace_id,
      registering_run_id: context.run_id,
      registering_tool_call_id: context.tool_call_id,
      repository_id: 42,
      repository: "handbean/project",
      workflow_id: 7,
      run_id: 99,
      run_attempt: 1,
      head_sha: @sha,
      instruction: "Inspect CI."
    }
  end

  defp collect_result_pages(after_id, through_id, limit, acc) do
    assert {:ok, page} = Facts.result_page(after_id, through_id, limit: limit)
    acc = acc ++ page.items

    if page.has_more?,
      do: collect_result_pages(page.cursor, through_id, limit, acc),
      else: acc
  end

  defp registration do
    %{
      "repository_id" => 42,
      "repository" => "handbean/project",
      "workflow_id" => 7,
      "run_id" => 99,
      "run_attempt" => 1,
      "head_sha" => @sha,
      "instruction" => "Inspect the failed jobs and explain the root cause."
    }
  end

  defp result(delivery_id) do
    %{
      delivery_id: delivery_id,
      repository_id: 42,
      repository: "handbean/project",
      workflow_id: 7,
      run_id: 99,
      run_attempt: 1,
      head_sha: @sha,
      conclusion: "success",
      url: "https://github.com/handbean/project/actions/runs/99"
    }
  end
end

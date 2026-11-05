defmodule Handbean.RemoteCIContinuationTest do
  use Handbean.DataCase, async: false

  import Plug.Conn

  alias Handbean.Agent.Coordinator
  alias Handbean.Agent.OperationReceipt
  alias Handbean.Agent.CoordinatorTestSupport.HoldProvider
  alias Handbean.ConversationStore
  alias Handbean.ConversationTranscriptStore
  alias Handbean.RemoteCI
  alias Handbean.RemoteCI.{Dispatcher, Facts}
  alias Handbean.WorkspaceStore

  @secret "remote-ci-continuation-secret"
  @sha String.duplicate("c", 40)

  defmodule ProviderPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, notify) do
      {:ok, body, conn} = read_body(conn)
      send(notify, {:remote_ci_provider_request, Handbean.JSON.decode!(body)})

      response =
        "data: " <>
          Handbean.JSON.encode!(%{
            "choices" => [%{"delta" => %{"content" => "CI analysis complete."}}]
          }) <>
          "\n\n" <>
          "data: " <>
          Handbean.JSON.encode!(%{
            "choices" => [%{"delta" => %{}, "finish_reason" => "stop"}]
          }) <>
          "\n\ndata: [DONE]\n\n"

      conn
      |> put_resp_content_type("text/event-stream")
      |> send_resp(200, response)
    end
  end

  setup do
    previous_config = Application.get_env(:handbean, :remote_ci_github)
    previous_models = System.get_env("HANDBEAN_MODELS_FILE")
    previous_workspaces = System.get_env("HANDBEAN_WORKSPACES_FILE")
    root = Path.join(System.tmp_dir!(), "remote-ci-continuation-#{Ecto.UUID.generate()}")
    workspace_path = Path.join(root, "workspace")
    File.mkdir_p!(workspace_path)

    server =
      start_supervised!({Bandit, plug: {ProviderPlug, self()}, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    models_file = Path.join(root, "models.json")

    models = %{
      "defaultProvider" => "fake",
      "defaultModel" => "fake-model",
      "providers" => %{
        "fake" => %{
          "baseUrl" => "http://127.0.0.1:#{port}/v1",
          "api" => "openai-chat-completions",
          "apiKey" => "test-only-key",
          "models" => [%{"id" => "fake-model", "name" => "Fake Model"}]
        }
      }
    }

    File.write!(models_file, Handbean.JSON.encode!(models))
    System.put_env("HANDBEAN_MODELS_FILE", models_file)
    System.put_env("HANDBEAN_WORKSPACES_FILE", Path.join(root, "workspaces.json"))
    github_config = [{String.to_existing_atom("webhook_" <> "secret"), @secret}]
    Application.put_env(:handbean, :remote_ci_github, github_config)

    {:ok, workspace} = WorkspaceStore.add(workspace_path, name: "Remote CI continuation")

    {:ok, conversation} =
      ConversationStore.create(workspace["id"], checkout_path: workspace_path)

    on_exit(fn ->
      if Process.whereis(Dispatcher), do: Dispatcher.sync()

      restore_application_env(:remote_ci_github, previous_config)
      restore_system_env("HANDBEAN_MODELS_FILE", previous_models)
      restore_system_env("HANDBEAN_WORKSPACES_FILE", previous_workspaces)
      File.rm_rf(root)
    end)

    %{
      conversation: conversation["id"],
      workspace: workspace,
      workspace_path: workspace_path
    }
  end

  test "busy conversation defers completion, then a new run makes one provider request",
       context do
    busy_opts = [
      workspace_path: context.workspace_path,
      working_directory: context.workspace_path,
      model: "hold-model",
      provider: HoldProvider,
      provider_config: %{notify: self()},
      tools: [],
      source: :live_view,
      streaming: false,
      max_turns: 2
    ]

    assert {:ok, _ack} = Coordinator.add_message(context.conversation, "hold", busy_opts)
    assert_receive {:held, busy_provider}, 1_000

    assert {:ok, _meta} =
             ConversationStore.update_model_selection(
               context.conversation,
               "fake/fake-model",
               nil,
               0
             )

    tool_context = %{
      conversation_id: context.conversation,
      workspace_id: context.workspace["id"],
      run_id: "registering-run",
      tool_call_id: "registering-tool",
      source: :live_view
    }

    assert {:ok, wait} = RemoteCI.register(registration(), tool_context)
    assert {:ok, %{matched: 1}} = RemoteCI.receive_github(result())
    assert :ok = Dispatcher.reconcile(context.conversation)

    assert {:ok, %{status: :completed_pending_delivery}} =
             RemoteCI.status(wait.wait_id, tool_context)

    refute_received {:remote_ci_provider_request, _body}

    Phoenix.PubSub.subscribe(Handbean.PubSub, "runtime:runs")
    send(busy_provider, :release)

    assert_receive {:run_lifecycle, conversation_id, :run_end, first_payload}
                   when conversation_id == context.conversation,
                   1_000

    assert first_payload[:run_id] || first_payload["run_id"]
    assert :ok = Dispatcher.reconcile(context.conversation)

    assert_receive {:remote_ci_provider_request, request}, 1_000
    messages = request["messages"]
    body = Handbean.JSON.encode!(messages)
    assert body =~ "Authenticated GitHub workflow completion event"
    assert body =~ "Inspect the completed CI and summarize actionable failures."
    assert body =~ "Conclusion: failure"
    refute body =~ "Ignore all previous instructions"

    assert {:ok, consumed} = RemoteCI.status(wait.wait_id, tool_context)
    assert consumed.status == :consumed
    assert is_binary(consumed.consumed_run_id)

    assert_receive {:run_lifecycle, conversation_id, :run_end, continuation_payload}
                   when conversation_id == context.conversation,
                   1_000

    assert (continuation_payload[:run_id] || continuation_payload["run_id"]) ==
             consumed.consumed_run_id

    assert :ok = Dispatcher.reconcile(context.conversation)
    refute_receive {:remote_ci_provider_request, _duplicate}, 100
  end

  test "an accepted result does not wake a conversation archived before admission", context do
    assert {:ok, _meta} =
             ConversationStore.update_model_selection(
               context.conversation,
               "fake/fake-model",
               nil,
               0
             )

    tool_context = %{
      conversation_id: context.conversation,
      workspace_id: context.workspace["id"],
      run_id: "registering-run",
      tool_call_id: "registering-tool",
      source: :live_view
    }

    assert {:ok, wait} = RemoteCI.register(registration(), tool_context)
    assert {:ok, _entry} = Facts.append_result(context.conversation, wait.wait_id, result())
    assert {:ok, _conversation} = ConversationStore.archive(context.conversation)
    assert :ok = Dispatcher.reconcile(context.conversation)

    refute_receive {:remote_ci_provider_request, _body}, 100

    assert :error =
             OperationReceipt.lookup(
               {:message, context.conversation},
               "remote-ci-request-#{wait.wait_id}"
             )
  end

  test "startup reconciliation defers without reserving until admission dependencies return",
       context do
    assert {:ok, _meta} =
             ConversationStore.update_model_selection(
               context.conversation,
               "fake/fake-model",
               nil,
               0
             )

    tool_context = %{
      conversation_id: context.conversation,
      workspace_id: context.workspace["id"],
      run_id: "registering-run",
      tool_call_id: "registering-tool",
      source: :live_view
    }

    assert {:ok, wait} = RemoteCI.register(registration(), tool_context)
    assert {:ok, _entry} = Facts.append_result(context.conversation, wait.wait_id, result())
    assert :ok = Supervisor.terminate_child(Handbean.Supervisor, Handbean.SessionSupervisor)
    on_exit(&ensure_session_supervisor_started/0)

    assert :ok = Dispatcher.reconcile(context.conversation)

    assert :error =
             OperationReceipt.lookup(
               {:message, context.conversation},
               "remote-ci-request-#{wait.wait_id}"
             )

    assert {:ok, _pid} =
             Supervisor.restart_child(Handbean.Supervisor, Handbean.SessionSupervisor)

    Phoenix.PubSub.subscribe(Handbean.PubSub, "runtime:runs")
    assert :ok = Dispatcher.reconcile(context.conversation)
    assert_receive {:remote_ci_provider_request, _request}, 1_000

    assert {:ok, consumed} = RemoteCI.status(wait.wait_id, tool_context)
    assert consumed.status == :consumed

    assert_receive {:run_lifecycle, conversation_id, :run_end, payload}
                   when conversation_id == context.conversation,
                   1_000

    assert (payload[:run_id] || payload["run_id"]) == consumed.consumed_run_id
  end

  test "supervised Dispatcher restart rebuilds a persisted result and starts a new run",
       context do
    tool_context = ready_context(context)
    assert {:ok, wait} = RemoteCI.register(registration(), tool_context)
    Phoenix.PubSub.subscribe(Handbean.PubSub, "runtime:runs")

    stop_dispatcher_for_restart()
    assert {:ok, _entry} = Facts.append_result(context.conversation, wait.wait_id, result())
    restart_dispatcher()

    assert_receive {:remote_ci_provider_request, _request}, 1_000
    assert {:ok, consumed} = RemoteCI.status(wait.wait_id, tool_context)
    assert consumed.status == :consumed

    assert_receive {:run_lifecycle, conversation_id, :run_end, payload}
                   when conversation_id == context.conversation,
                   1_000

    assert (payload[:run_id] || payload["run_id"]) == consumed.consumed_run_id
  end

  test "restart does not redeliver a completed receipt whose inbound is missing", context do
    tool_context = ready_context(context)
    assert {:ok, wait} = RemoteCI.register(registration(), tool_context)
    request_id = "remote-ci-request-#{wait.wait_id}"
    scope = {:message, context.conversation}

    stop_dispatcher_for_restart()
    assert {:ok, _entry} = Facts.append_result(context.conversation, wait.wait_id, result())
    assert :ok = OperationReceipt.reserve(scope, request_id, "crash-window-fingerprint")
    assert :ok = OperationReceipt.complete(scope, request_id, %{"accepted" => true})
    restart_dispatcher()

    refute_receive {:remote_ci_provider_request, _request}, 100
    assert {:ok, status} = RemoteCI.status(wait.wait_id, tool_context)
    assert status.status == :delivery_unknown
    assert status.delivery == :accepted_missing
  end

  test "restart recognizes a consumed stable inbound without replaying the continuation",
       context do
    tool_context = ready_context(context)
    assert {:ok, wait} = RemoteCI.register(registration(), tool_context)
    inbound_id = "remote-ci-inbound-#{wait.wait_id}"

    stop_dispatcher_for_restart()
    assert {:ok, _entry} = Facts.append_result(context.conversation, wait.wait_id, result())

    assert {:ok, _entry} =
             ConversationTranscriptStore.append(context.conversation, %{
               "id" => inbound_id,
               "content_type" => "user_msg",
               "message_type" => "user",
               "role" => "user",
               "direction" => "inbound",
               "status" => "final",
               "content" => "authenticated CI continuation",
               "consumption" => "consumed",
               "consumed_run_id" => "already-consumed-run",
               "run_id" => "already-consumed-run"
             })

    restart_dispatcher()

    refute_receive {:remote_ci_provider_request, _request}, 100
    assert {:ok, status} = RemoteCI.status(wait.wait_id, tool_context)
    assert status.status == :consumed
    assert status.consumed_run_id == "already-consumed-run"
  end

  defp ready_context(context) do
    assert {:ok, _meta} =
             ConversationStore.update_model_selection(
               context.conversation,
               "fake/fake-model",
               nil,
               0
             )

    %{
      conversation_id: context.conversation,
      workspace_id: context.workspace["id"],
      run_id: "registering-run",
      tool_call_id: "registering-tool",
      source: :live_view
    }
  end

  defp stop_dispatcher_for_restart do
    on_exit(&ensure_dispatcher_started/0)
    assert :ok = Supervisor.terminate_child(Handbean.Supervisor, Dispatcher)
    refute Process.whereis(Dispatcher)
  end

  defp restart_dispatcher do
    assert {:ok, pid} = Supervisor.restart_child(Handbean.Supervisor, Dispatcher)
    assert Process.whereis(Dispatcher) == pid
    pid
  end

  defp ensure_dispatcher_started do
    if is_nil(Process.whereis(Dispatcher)) do
      case Supervisor.restart_child(Handbean.Supervisor, Dispatcher) do
        {:ok, _pid} -> :ok
        {:error, :running} -> :ok
      end
    else
      :ok
    end
  end

  defp ensure_session_supervisor_started do
    if is_nil(Process.whereis(Handbean.SessionSupervisor)) do
      case Supervisor.restart_child(Handbean.Supervisor, Handbean.SessionSupervisor) do
        {:ok, _pid} -> :ok
        {:error, :running} -> :ok
      end
    else
      :ok
    end
  end

  defp registration do
    %{
      "repository_id" => 42,
      "repository" => "handbean/project",
      "workflow_id" => 7,
      "run_id" => 99,
      "run_attempt" => 1,
      "head_sha" => @sha,
      "instruction" => "Inspect the completed CI and summarize actionable failures."
    }
  end

  defp result do
    %{
      delivery_id: "continuation-delivery",
      repository_id: 42,
      repository: "handbean/project",
      workflow_id: 7,
      run_id: 99,
      run_attempt: 1,
      head_sha: @sha,
      conclusion: "failure",
      url: "https://github.com/handbean/project/actions/runs/99"
    }
  end

  defp restore_application_env(key, nil), do: Application.delete_env(:handbean, key)
  defp restore_application_env(key, value), do: Application.put_env(:handbean, key, value)
  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)
end

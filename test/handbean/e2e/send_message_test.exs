defmodule Handbean.E2E.SendMessageTest do
  use ExUnit.Case, async: false

  alias Handbean.Agent.{Coordinator, Runner}
  alias Handbean.PubSub.{Projection, Session}
  alias Handbean.TestSupport.E2EHarness
  alias Handbean.Tool.Builtin.{SendMessage, Write}

  @moduletag :e2e

  defmodule HoldJob do
    @behaviour Handbean.Agent.Tool
    def name, do: "hold_job"
    def description, do: "Start controlled background work"
    def input_schema, do: %{type: "object", properties: %{}}
    def concurrent?, do: false

    def execute(_input, context) do
      owner = Application.fetch_env!(:handbean, :send_message_test_owner)
      workspace = context.working_directory

      Handbean.Jobs.start_beam(
        :script,
        fn _sink ->
          send(owner, {:background_work, self()})

          receive do
            :finish ->
              File.write!(Path.join(workspace, "background.txt"), "finished once")
              {:ok, "done"}
          end
        end,
        30_000,
        10,
        context
      )
      |> Handbean.Jobs.format()
    end
  end

  test "an aside wakes a long status wait and receives a reply while the same job keeps running" do
    %{workspace: workspace} = E2EHarness.isolate_home!("send-message-steer")
    Application.put_env(:handbean, :send_message_test_owner, self())
    on_exit(fn -> Application.delete_env(:handbean, :send_message_test_owner) end)

    {:ok, conversation} =
      Handbean.ConversationStore.create("message-steer", checkout_path: workspace)

    id = conversation["id"]
    assert {:ok, _} = Handbean.Permissions.ConversationMode.update(id, :yolo)
    :ok = Session.subscribe(id)
    on_exit(fn -> E2EHarness.cancel!(id) end)

    script = fn messages, _tools ->
      results = Enum.filter(messages, &(&1.role == :tool_result))

      job_id =
        case Enum.at(results, 1) do
          nil ->
            nil

          result ->
            [json | _] = String.split(hd(result.content).content, "\n")
            Handbean.JSON.decode!(json)["job_id"]
        end

      case length(results) do
        0 ->
          {:tools, [%{name: "send_message", input: %{"message" => "收到，我开始处理。"}}]}

        1 ->
          {:tools, [%{name: "hold_job", input: %{}}]}

        2 ->
          {:tools, [%{name: "job_status", input: %{"job_id" => job_id, "wait_ms" => 30_000}}]}

        3 ->
          if Enum.any?(messages, &(Handbean.Agent.Message.text(&1) == "顺便问一下，还在处理吗？")) do
            {:tools, [%{name: "send_message", input: %{"message" => "还在处理，后台任务仍在继续。"}}]}
          else
            "Failed to receive the aside"
          end

        4 ->
          {:tools, [%{name: "job_status", input: %{"job_id" => job_id, "wait_ms" => 30_000}}]}

        _ ->
          "后台工作完成。"
      end
    end

    opts = [
      workspace_path: workspace,
      working_directory: workspace,
      model: "fake-model",
      provider: Handbean.TestSupport.FakeProvider,
      provider_config: %{scenario: {:script, script}},
      tools: [SendMessage, HoldJob, Handbean.Tool.Builtin.JobStatus],
      source: :cli,
      streaming: false
    ]

    assert {:ok, %{action: :started, run_id: run_id}} =
             Coordinator.add_message(id, "Start the background work", opts)

    assert_receive {:background_work, worker}, 5_000
    assert_receive {:agent_event, %{kind: :tool_start, payload: %{tool: "job_status"}}}, 5_000

    assert {:ok, %{action: :enqueued, run_id: ^run_id}} =
             Coordinator.add_message(id, "顺便问一下，还在处理吗？", opts)

    assert_receive {:agent_event, %{kind: :message_delta, payload: %{text: "还在处理，后台任务仍在继续。"}}},
                   5_000

    assert Process.alive?(worker)
    refute File.exists?(Path.join(workspace, "background.txt"))
    entries = E2EHarness.transcript(id)
    poll = Enum.find(entries, &(&1["tool_name"] == "job_status"))
    assert poll["output"] =~ "user_message"
    assert Enum.count(entries, &(&1["tool_name"] == "hold_job")) == 1

    send(worker, :finish)
    assert %{status: status} = E2EHarness.await_run_end(id)
    assert status in [:completed, "completed"]
    assert File.read!(Path.join(workspace, "background.txt")) == "finished once"
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Handbean.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Handbean.Repo, {:shared, self()})
    :ok
  end

  test "messages arrive durably before later work, replay once, and leave the run active" do
    %{workspace: workspace} = E2EHarness.isolate_home!("send-message")

    {:ok, conversation} =
      Handbean.ConversationStore.create("message-ws", checkout_path: workspace)

    id = conversation["id"]
    assert {:ok, _} = Handbean.Permissions.ConversationMode.update(id, :yolo)
    :ok = Session.subscribe(id)
    on_exit(fn -> E2EHarness.cancel!(id) end)
    owner = self()

    script = fn messages, _tools ->
      case Enum.count(messages, &(&1.role == :tool_result)) do
        0 ->
          {:tools,
           [
             %{name: "send_message", input: %{"message" => "正在检查，稍后继续。"}},
             %{name: "send_message", input: %{"message" => "第二条独立消息。"}}
           ]}

        1 ->
          send(owner, {:messages_sent, self()})

          receive do
            :continue ->
              {:tools,
               [%{name: "write", input: %{"file_path" => "result.txt", "content" => "done"}}]}
          end

        _ ->
          "工作完成。"
      end
    end

    assert {:ok, %{action: :started}} =
             Coordinator.add_message(id, "Report progress and then create result.txt",
               workspace_path: workspace,
               working_directory: workspace,
               model: "fake-model",
               provider: Handbean.TestSupport.FakeProvider,
               provider_config: %{scenario: {:script, script}},
               tools: [SendMessage, Write],
               source: :cli,
               streaming: false
             )

    assert_receive {:messages_sent, provider}, 5_000
    [{runner, %{run_id: run_id}}] = Registry.lookup(Handbean.AgentRunRegistry, id)
    assert Runner.active?(id, run_id, runner)
    refute File.exists?(Path.join(workspace, "result.txt"))

    entries = E2EHarness.transcript(id)
    messages = Enum.filter(entries, &(&1["role"] == "assistant"))
    assert Enum.map(messages, & &1["content"]) == ["正在检查，稍后继续。", "第二条独立消息。"]
    assert Enum.all?(messages, &(&1["status"] == "completed" and &1["phase"] == "commentary"))

    assert_receive {:agent_event, %{kind: :message_delta, payload: %{text: "正在检查，稍后继续。"} = patch}}
    assert {:ok, projected} = Projection.text_patch([], patch)
    assert projected["status"] == "completed"
    assert projected["content"] == hd(messages)["content"]
    assert :ignore = Projection.text_patch([projected], patch)

    first = hd(messages)
    assert :ok = Runner.send_message(runner, id, run_id, first["tool_call_id"], first["content"])

    assert {:error, :message_conflict} =
             Runner.send_message(runner, id, run_id, first["tool_call_id"], "changed")

    assert {:error, _, %{side_effect: :not_started, code: :run_not_active}} =
             SendMessage.execute(%{"message" => "stale message"}, %{
               runner_pid: runner,
               conversation_id: id,
               run_id: "stale",
               tool_call_id: "new-call"
             })

    assert {:error, _} =
             Runner.send_message(
               runner,
               "another-conversation",
               run_id,
               "new-call",
               "wrong target"
             )

    assert Enum.count(E2EHarness.transcript(id), &(&1["role"] == "assistant")) == 2

    send(provider, :continue)
    assert %{status: status} = E2EHarness.await_run_end(id)
    assert status in [:completed, "completed"]
    assert File.read!(Path.join(workspace, "result.txt")) == "done"

    assert ["正在检查，稍后继续。", "第二条独立消息。", "工作完成。"] ==
             id
             |> E2EHarness.transcript()
             |> Enum.filter(&(&1["role"] == "assistant"))
             |> Enum.map(& &1["content"])
  end
end

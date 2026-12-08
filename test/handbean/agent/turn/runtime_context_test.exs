defmodule Handbean.Agent.Turn.RuntimeContextTest do
  use Handbean.DataCase, async: false

  alias Handbean.Agent.{
    CompactionCheckpoint,
    Config,
    Coordinator,
    CoordinatorTestSupport,
    Message,
    State
  }

  alias Handbean.Agent.Turn.RuntimeContext
  alias Handbean.Attachments.History
  alias Handbean.ConversationTranscriptStore
  alias Handbean.Memory.MemoryStore

  setup context do
    CoordinatorTestSupport.setup_coordinator(context)
  end

  defmodule Provider do
    @behaviour Handbean.Agent.Provider

    def complete(messages, tools, config) do
      stage = if List.last(messages).role == :tool_result, do: :final, else: :initial
      send(config.notify, {:request, config.run, stage, messages, tools, config, self()})

      if stage == :final do
        receive do
          :finish ->
            {:ok,
             %{
               stop_reason: :end_turn,
               messages: [Message.assistant("Completed #{config.run}")],
               usage: %{}
             }}
        after
          5_000 -> {:error, :test_release_timeout}
        end
      else
        {:ok,
         %{
           stop_reason: :tool_use,
           messages: [
             Message.tool_use([
               %{
                 type: "tool_use",
                 id: "read-#{config.run}",
                 name: "read",
                 input: %{"file_path" => "evidence.txt"}
               }
             ])
           ],
           usage: %{}
         }}
      end
    end

    def stream(messages, tools, config, _callback), do: complete(messages, tools, config)
  end

  test "three Coordinator runs reload immutable user metadata and preserve the complete sent wire prefix" do
    workspace = CoordinatorTestSupport.tmp_no_policy_workspace()
    File.write!(Path.join(workspace, "evidence.txt"), "Distinct tool result evidence\n")
    workspace_id = "cache-#{Ecto.UUID.generate()}"
    {:ok, conversation} = Handbean.ConversationStore.create(workspace_id)
    id = conversation["id"]
    {:ok, _} = Handbean.Permissions.ConversationMode.update(id, :yolo, source: :test)

    Enum.reduce(1..3, nil, fn run, previous ->
      if run < 3 do
        assert {:ok, _} =
                 MemoryStore.learn("cache memory marker fact #{run}", :fact,
                   workspace_id: workspace_id,
                   memory_scope: :workspace,
                   privacy_mode: :standard,
                   short_term: true
                 )
      end

      opts = [
        workspace_path: workspace,
        working_directory: workspace,
        model: "fake-model",
        provider: Provider,
        provider_config: %{notify: self(), run: run},
        tools: [Handbean.Tool.Builtin.Read],
        allowed_tools: ["read"],
        source: :cli,
        max_turns: 4,
        max_tokens: 100_000,
        streaming: false,
        om: %{memory_scope: "workspace", privacy_mode: "standard"},
        message_id: "cache-user-#{run}"
      ]

      opts =
        if run == 2 do
          assert {:ok, _} =
                   Handbean.Agent.TranscriptPersistence.append_inbound(
                     id,
                     "cache memory marker request #{run}",
                     transcript_id: "cache-user-#{run}"
                   )

          Keyword.put(opts, :persist_inbound?, false)
        else
          opts
        end

      assert {:ok, %{action: :started}} =
               Coordinator.add_message(id, "cache memory marker request #{run}", opts)

      assert_receive {:request, ^run, :initial, initial, tools, config, _}, 5_000

      if previous do
        {sent, previous_tools, previous_config} = previous
        assert wire(Enum.take(initial, length(sent)), config) == wire(sent, previous_config)
        assert tools == previous_tools
        assert Enum.any?(sent, &(&1.role == :tool_result))
        assert Enum.any?(sent, &(Message.tool_calls(&1) != []))
      end

      current = List.last(initial)

      if run < 3 do
        assert Message.text(current) =~ "<runtime_context>"
        assert Message.text(current) =~ "fact #{run}"
        if run == 2, do: refute(Message.text(current) =~ "fact 1")
      else
        refute Message.text(current) =~ "<runtime_context>"
      end

      assert_receive {:request, ^run, :final, sent, final_tools, final_config, provider}, 5_000
      assert {:ok, %{run_supervisor: supervisor}} = Coordinator.status(id)
      ref = Process.monitor(supervisor)
      send(provider, :finish)
      assert_receive {:DOWN, ^ref, :process, ^supervisor, _}, 5_000

      {:ok, entries} = ConversationTranscriptStore.list(id)
      users = Enum.filter(entries, &(&1["role"] == "user"))

      assert Enum.map(users, & &1["content"]) ==
               Enum.map(1..run, &"cache memory marker request #{&1}")

      assert Enum.all?(users, &(not String.contains?(&1["content"], "<runtime_context>")))

      raw =
        Handbean.Repo.get_by!(Handbean.Storage.ConversationEntry,
          conversation_id: id,
          entry_id: "cache-user-1"
        )

      assert raw.payload["runtime_context"]["text"] =~ "fact 1"
      reloaded = History.to_messages(entries, workspace, id)
      assert hd(reloaded).runtime_context == hd(users)["runtime_context"]
      {sent, final_tools, final_config}
    end)
  end

  test "handoff changes bind once, repeated handoffs add nothing, and final instructions stay temporary" do
    config = %Config{context: %{origin_conversation_id: "parent", handoff_id: "one"}}
    first = RuntimeContext.prepare(State.init(config, Message.user("first")))

    second =
      RuntimeContext.prepare(State.init(config, first.messages ++ [Message.user("second")]))

    assert List.last(second.messages).runtime_context == nil
    changed = %{config | context: %{origin_conversation_id: "parent", handoff_id: "two"}}

    third =
      RuntimeContext.prepare(State.init(changed, second.messages ++ [Message.user("third")]))

    assert List.last(third.messages).runtime_context["text"] =~ "active_handoff_id: two"
    assert hd(third.messages).runtime_context == hd(first.messages).runtime_context
    assert RuntimeContext.prepare(third).messages == third.messages
    normal = RuntimeContext.project(third.messages, third, %{})
    final = RuntimeContext.project(third.messages, third, %{final_turn?: true})
    assert Enum.drop(final, -1) == normal
    assert Message.text(List.last(final)) =~ "final agent step"
    assert Enum.map(third.messages, & &1.content) == ["first", "second", "third"]
  end

  test "binding preserves an edited context view and the original user text independently" do
    message = %Message{role: :user, content: "original", id: "user"}
    state = State.init(%Config{}, message)

    state = %{
      state
      | model_context: [%{message | content: "edited view"}],
        context_base_count: 1,
        runtime_context: %{relevant_memory: "new fact"}
    }

    bound = RuntimeContext.prepare(state)
    [projected] = RuntimeContext.project(Handbean.Agent.ModelContext.visible(bound), bound, %{})
    assert projected.content =~ "edited view\n\n<runtime_context>"
    assert projected.content =~ "new fact"
    assert hd(bound.messages).content == "original"
  end

  test "checkpoint provenance accepts reloaded metadata and its digest protects the binding" do
    {:ok, conversation} = Handbean.ConversationStore.create("checkpoint-runtime")
    id = conversation["id"]

    {:ok, _} =
      ConversationTranscriptStore.append(id, %{
        "id" => "first",
        "role" => "user",
        "content_type" => "user_msg",
        "content" => "request"
      })

    {:ok, _} =
      ConversationTranscriptStore.append(id, %{
        "id" => "answer",
        "role" => "assistant",
        "content_type" => "assistant_msg",
        "content" => "answer",
        "status" => "completed"
      })

    {:ok, _} =
      ConversationTranscriptStore.append(id, %{
        "id" => "recent",
        "role" => "user",
        "content_type" => "user_msg",
        "content" => "next"
      })

    metadata = %{
      "text" => "immutable fact",
      "memory_ids" => ["7"],
      "memory_texts" => ["immutable fact"],
      "handoff_context" => ""
    }

    assert :ok = RuntimeContext.persist(id, "first", metadata, [])
    assert :ok = RuntimeContext.persist(id, "first", metadata, [])

    assert {:error, :runtime_context_already_bound} =
             RuntimeContext.persist(id, "first", %{metadata | "text" => "changed"}, [])

    {:ok, entries} = ConversationTranscriptStore.list(id)
    [first, answer, recent] = History.to_messages(entries, nil, id)

    event = %{
      first: first,
      previous_summary: nil,
      messages_to_summarize: [answer],
      recent: [recent],
      summary: "Summary"
    }

    assert :ok = CompactionCheckpoint.precheck_entries(entries, event)
    assert {:ok, checkpoint} = CompactionCheckpoint.persist(id, event, [])
    {:ok, persisted} = ConversationTranscriptStore.list(id)
    assert CompactionCheckpoint.valid?(checkpoint, persisted)
    assert {:ok, _} = CompactionCheckpoint.projection(persisted)
    assert hd(History.to_messages(persisted, nil, id)).runtime_context == metadata

    altered =
      List.update_at(
        persisted,
        0,
        &Map.put(&1, "runtime_context", %{metadata | "text" => "changed"})
      )

    refute CompactionCheckpoint.valid?(checkpoint, altered)
  end

  defp wire(messages, config) do
    messages
    |> Handbean.Agent.Provider.OpenAI.build_input_items(config)
    |> Handbean.JSON.encode!()
  end
end

defmodule Handbean.Agent.RunnerModelSwitchTest do
  use Handbean.DataCase, async: false

  import Handbean.TestSupport.RuntimeLifecycle

  alias Handbean.Agent.{Config, Coordinator, Message, Runner}
  alias Handbean.PubSub.Session

  setup do
    old_home = System.get_env("HOME")
    home_dir = Path.join(System.tmp_dir!(), "handbean_model_switch_#{Ecto.UUID.generate()}")
    File.mkdir_p!(home_dir)
    System.put_env("HOME", home_dir)

    case Handbean.Tool.Registry.get("read") do
      {:ok, _} -> :ok
      :error -> Handbean.Tool.Registry.register(Handbean.Tool.Builtin.Read)
    end

    {:ok, conversation} = Handbean.ConversationStore.create("default", timeline: [])
    sid = conversation["id"]

    assert {:ok, _metadata} =
             Handbean.Permissions.ConversationMode.update(sid, :yolo, source: :test)

    on_exit(fn ->
      try do
        stop_run!(sid)
        drain_terminal_callbacks!()
        sync_runtime_observers!()
        stop_search_index!(home_dir)
      after
        if old_home, do: System.put_env("HOME", old_home), else: System.delete_env("HOME")
        File.rm_rf(home_dir)
      end
    end)

    %{sid: sid}
  end

  defmodule BoundaryProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(messages, tool_defs, config) do
      notify = Map.fetch!(config, :notify)
      label = Map.fetch!(config, :label)
      actual_request? = Enum.any?(tool_defs, &(Map.get(&1, :name) == "read"))

      if actual_request? do
        send(notify, {:model_switch_provider_request, label, config.model, self()})
        complete_actual_request(messages)
      else
        {:ok,
         %{
           stop_reason: :end_turn,
           messages: [Message.assistant("summary")],
           usage: %{input_tokens: 1, output_tokens: 1},
           response_metadata: %{}
         }}
      end
    end

    defp complete_actual_request(messages) do
      if Enum.any?(messages, &(&1.role == :tool_result)) do
        receive do
          :finish -> :ok
        after
          5_000 -> raise "final provider fixture timed out"
        end

        {:ok,
         %{
           stop_reason: :end_turn,
           messages: [Message.assistant("done")],
           usage: %{input_tokens: 1, output_tokens: 1},
           response_metadata: %{}
         }}
      else
        receive do
          :continue -> :ok
        after
          5_000 -> raise "provider fixture timed out"
        end

        {:ok,
         %{
           stop_reason: :tool_use,
           messages: [
             Message.tool_use([
               %{
                 type: "tool_use",
                 id: "read-model-switch",
                 name: "read",
                 input: %{"file_path" => "mix.exs", "limit" => 1}
               }
             ])
           ],
           usage: %{input_tokens: 1, output_tokens: 1},
           response_metadata: %{}
         }}
      end
    end

    @impl true
    def stream(messages, tool_defs, config, _on_chunk), do: complete(messages, tool_defs, config)
  end

  defmodule AdvisorSwitchProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, defs, config) do
      send(
        config.notify,
        {:advisor_switch_request, config.model, Enum.map(defs, & &1.name), config.system_prompt,
         self()}
      )

      receive do
        :advance ->
          {:ok,
           %{
             stop_reason: :tool_use,
             messages: [
               Message.tool_use([
                 %{
                   type: "tool_use",
                   id: Ecto.UUID.generate(),
                   name: "read",
                   input: %{"file_path" => "mix.exs", "limit" => 1}
                 }
               ])
             ],
             usage: %{input_tokens: 1, output_tokens: 1},
             response_metadata: %{}
           }}

        :finish ->
          {:ok,
           %{
             stop_reason: :end_turn,
             messages: [Message.assistant("done")],
             usage: %{input_tokens: 1, output_tokens: 1},
             response_metadata: %{}
           }}
      end
    end

    @impl true
    def stream(messages, defs, config, _on_chunk), do: complete(messages, defs, config)
  end

  defmodule CaptureSwitchFailure do
    @behaviour Handbean.Agent.Middleware

    @impl true
    def call(:on_error, state) do
      send(state.config.provider_config.notify, {:advisor_switch_failed, state.config})
      state
    end

    def call(_hook, state), do: state
  end

  defmodule InvalidSwitchProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def context_editing?, do: raise("invalid switched provider")

    @impl true
    def complete(_messages, _tool_defs, _config), do: {:error, "must not be called"}
  end

  defmodule RetryProvider do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, _tool_defs, config) do
      calls = Process.get({__MODULE__, :calls}, 0)
      Process.put({__MODULE__, :calls}, calls + 1)
      send(config.notify, {:model_switch_retry_request, calls + 1, config.label, config.model})

      if calls == 0 do
        {:error, "HTTP request failed: %Finch.TransportError{reason: :closed}"}
      else
        {:ok,
         %{
           stop_reason: :end_turn,
           messages: [Message.assistant("retried")],
           usage: %{input_tokens: 1, output_tokens: 1},
           response_metadata: %{}
         }}
      end
    end

    @impl true
    def stream(messages, tool_defs, config, _on_chunk), do: complete(messages, tool_defs, config)
  end

  test "model reconfiguration preserves the effective runtime config" do
    callback = fn _event, _config -> :ok end

    current =
      Config.from_opts(
        provider: BoundaryProvider,
        provider_config: %{provider: "sol"},
        model: "sol-model",
        reasoning_level: "medium",
        system_prompt: "runtime-marker",
        context: %{run_deadline: 123, mcp_scope: [project: nil]},
        allowed_tools: ["read"]
      )

    current = %{
      current
      | on_compaction_complete: callback,
        system_prompt: current.system_prompt <> "\nstartup-transform"
    }

    switched =
      Config.reconfigure_model(current,
        provider: RetryProvider,
        provider_config: %{
          provider: "grok",
          model_meta: %{"contextWindow" => 64_000}
        },
        model: "grok-model",
        reasoning_level: "high"
      )

    assert switched.provider == RetryProvider
    assert switched.model == "grok-model"
    assert switched.reasoning_level == "high"
    assert switched.max_tokens == 64_000
    assert switched.on_compaction_complete == callback
    assert switched.context == current.context
    assert switched.allowed_tools == ["read"]
    assert switched.system_prompt =~ "runtime-marker"
    assert switched.system_prompt =~ "startup-transform"
  end

  test "committed model switches update advisor tools and prompt, then restore them", %{sid: sid} do
    home = System.fetch_env!("HOME")
    File.write!(Path.join(home, "mix.exs"), "sample\n")

    settings = %{
      Handbean.Settings.ModelAISettings.defaults()
      | advisor_mode: :custom,
        advisor_model: "stepfun/step-router-v1",
        advisor_reasoning: "high"
    }

    assert :ok = Handbean.Settings.ModelAIOverride.save({:workspace, home}, settings)
    Handbean.Tool.Registry.register(Handbean.Tool.Builtin.Advisor)

    run_opts = [
      workspace_path: home,
      working_directory: home,
      model: "step-5-preview",
      provider: AdvisorSwitchProvider,
      provider_config: %{provider_key: "stepfun", notify: self()},
      tools: [Handbean.Tool.Builtin.Read, Handbean.Tool.Builtin.Advisor],
      allowed_tools: ["read", "advisor"],
      middleware: [],
      mcp: false,
      source: :cli,
      system_prompt: "runtime-marker",
      max_turns: 4
    ]

    assert {:ok, %{run_pid: runner, run_id: run_id}} =
             Coordinator.start_run(sid, "start", run_opts)

    assert_receive {:advisor_switch_request, "step-5-preview", first_tools, first_prompt, task},
                   2_000

    assert "advisor" in first_tools
    assert first_prompt =~ "An advisor tool is available"

    switch = fn ref, model, revision ->
      Runner.request_model_switch(sid, run_id, %{
        model_ref: ref,
        expected_revision: revision,
        run_opts: [
          model: model,
          selected_model: ref,
          provider: AdvisorSwitchProvider,
          provider_config: %{provider_key: "stepfun", notify: self()}
        ]
      })
    end

    assert {:ok, %{status: :accepted}} = switch.("stepfun/step-router-v1", "step-router-v1", 0)
    assert {:ok, %{active_model: %{model: "step-5-preview"}}} = Runner.status(sid)
    send(task, :advance)

    assert_receive {:advisor_switch_request, "step-router-v1", same_tools, same_prompt, ^task},
                   2_000

    refute "advisor" in same_tools
    assert same_prompt =~ "same model"
    refute same_prompt =~ "An advisor tool is available"

    assert {:ok, %{status: :accepted}} = switch.("stepfun/step-5-preview", "step-5-preview", 1)
    send(task, :advance)

    assert_receive {:advisor_switch_request, "step-5-preview", restored_tools, restored_prompt,
                    ^task},
                   2_000

    assert "advisor" in restored_tools
    assert restored_prompt =~ "An advisor tool is available"
    refute restored_prompt =~ "same model"
    assert restored_prompt =~ "runtime-marker"
    send(task, :finish)
    assert_eventually(fn -> refute Process.alive?(runner) end)
  end

  test "initially identical advisor recovers and cancelled pending switches preserve availability",
       %{sid: sid} do
    home = System.fetch_env!("HOME")
    File.write!(Path.join(home, "mix.exs"), "sample\n")

    settings = %{
      Handbean.Settings.ModelAISettings.defaults()
      | advisor_mode: :custom,
        advisor_model: "stepfun/step-router-v1"
    }

    assert :ok = Handbean.Settings.ModelAIOverride.save({:workspace, home}, settings)
    Handbean.Tool.Registry.register(Handbean.Tool.Builtin.Advisor)

    opts = [
      workspace_path: home,
      working_directory: home,
      selected_model: "stepfun/step-router-v1",
      model: "step-router-v1",
      reasoning_level: "medium",
      provider: AdvisorSwitchProvider,
      provider_config: %{provider_key: "stepfun", notify: self()},
      tools: [Handbean.Tool.Builtin.Read, Handbean.Tool.Builtin.Advisor],
      allowed_tools: ["read", "advisor"],
      middleware: [],
      mcp: false,
      source: :cli,
      system_prompt: "runtime-marker",
      max_turns: 5
    ]

    assert {:ok, %{run_pid: runner, run_id: run_id}} = Coordinator.start_run(sid, "start", opts)
    assert_receive {:advisor_switch_request, "step-router-v1", tools, prompt, task}, 2_000
    refute "advisor" in tools
    assert prompt =~ "same model"

    switch = fn model, revision ->
      ref = "stepfun/" <> model

      Runner.request_model_switch(sid, run_id, %{
        model_ref: ref,
        expected_revision: revision,
        reasoning_level: "medium",
        run_opts: [
          selected_model: ref,
          model: model,
          provider: AdvisorSwitchProvider,
          provider_config: %{provider_key: "stepfun", notify: self()}
        ]
      })
    end

    assert {:ok, %{status: :accepted}} = switch.("step-5-preview", 0)
    assert {:ok, %{status: :cancelled}} = switch.("step-router-v1", 1)
    send(task, :advance)

    assert_receive {:advisor_switch_request, "step-router-v1", still_hidden, hidden_prompt,
                    ^task},
                   2_000

    refute "advisor" in still_hidden
    assert hidden_prompt =~ "same model"

    assert {:ok, %{status: :accepted}} = switch.("step-5-preview", 2)
    send(task, :advance)

    assert_receive {:advisor_switch_request, "step-5-preview", restored, restored_prompt, ^task},
                   2_000

    assert "advisor" in restored
    refute restored_prompt =~ "same model"

    assert {:ok, %{status: :accepted}} = switch.("step-router-v1", 3)
    assert {:ok, %{status: :cancelled}} = switch.("step-5-preview", 4)
    send(task, :advance)

    assert_receive {:advisor_switch_request, "step-5-preview", still_visible, visible_prompt,
                    ^task},
                   2_000

    assert "advisor" in still_visible
    assert visible_prompt =~ "An advisor tool is available"
    refute visible_prompt =~ "same model"
    send(task, :finish)
    assert_eventually(fn -> refute Process.alive?(runner) end)
  end

  test "failed switch leaves the previous advisor configuration and prompt active", %{sid: sid} do
    home = System.fetch_env!("HOME")
    File.write!(Path.join(home, "mix.exs"), "sample\n")

    settings = %{
      Handbean.Settings.ModelAISettings.defaults()
      | advisor_mode: :custom,
        advisor_model: "stepfun/step-router-v1"
    }

    assert :ok = Handbean.Settings.ModelAIOverride.save({:workspace, home}, settings)
    Handbean.Tool.Registry.register(Handbean.Tool.Builtin.Advisor)

    opts = [
      workspace_path: home,
      working_directory: home,
      selected_model: "stepfun/step-5-preview",
      model: "step-5-preview",
      provider: AdvisorSwitchProvider,
      provider_config: %{provider_key: "stepfun", notify: self()},
      tools: [Handbean.Tool.Builtin.Read, Handbean.Tool.Builtin.Advisor],
      allowed_tools: ["read", "advisor"],
      middleware: [CaptureSwitchFailure],
      mcp: false,
      source: :cli,
      system_prompt: "runtime-marker",
      max_turns: 3
    ]

    assert {:ok, %{run_pid: runner, run_id: run_id}} = Coordinator.start_run(sid, "start", opts)
    assert_receive {:advisor_switch_request, "step-5-preview", tools, prompt, task}, 2_000
    assert "advisor" in tools
    assert prompt =~ "An advisor tool is available"

    assert {:ok, %{status: :accepted}} =
             Runner.request_model_switch(sid, run_id, %{
               model_ref: "stepfun/step-router-v1",
               expected_revision: 0,
               run_opts: [
                 selected_model: "stepfun/step-router-v1",
                 model: "step-router-v1",
                 provider: InvalidSwitchProvider,
                 provider_config: %{provider_key: "stepfun"}
               ]
             })

    monitor = Process.monitor(runner)
    send(task, :advance)
    assert_receive {:advisor_switch_failed, config}, 2_000
    assert config.model == "step-5-preview"
    assert Handbean.Agent.Advisor.tool_visible?(config.advisor)
    assert "advisor" in Handbean.Agent.Tool.Executor.authorized_tools(config)
    assert config.system_prompt =~ "An advisor tool is available"
    refute config.system_prompt =~ "same model"
    assert_receive {:DOWN, ^monitor, :process, ^runner, _}, 2_000
  end

  test "existing advisor follow-ups use its saved model and the committed parent model", %{
    sid: sid
  } do
    home = System.fetch_env!("HOME")
    File.write!(Path.join(home, "mix.exs"), "sample\n")

    settings = %{
      Handbean.Settings.ModelAISettings.defaults()
      | advisor_mode: :custom,
        advisor_model: "stepfun/step-router-v1"
    }

    assert :ok = Handbean.Settings.ModelAIOverride.save({:workspace, home}, settings)

    previous = Application.get_env(:handbean, :test_provider)

    Application.put_env(:handbean, :test_provider, %{
      module: AdvisorSwitchProvider,
      scenario: :advisor_test,
      provider_config: %{
        api_key: "test",
        req_options: [plug: {Req.Test, __MODULE__}, retry: false]
      }
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:handbean, :test_provider, previous),
        else: Application.delete_env(:handbean, :test_provider)
    end)

    Req.Test.set_req_test_to_shared()
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:advisor_provider_request, body})

      if body =~ "Review the revision" do
        send(owner, {:advisor_follow_up_waiting, self()})

        receive do
          :finish_advisor_follow_up -> :ok
        after
          5_000 -> raise "advisor follow-up fixture timed out"
        end
      end

      Req.Test.json(conn, %{
        id: "response",
        object: "chat.completion",
        choices: [
          %{
            index: 0,
            message: %{role: "assistant", content: "Prior advisor report"},
            finish_reason: "stop"
          }
        ],
        usage: %{prompt_tokens: 1, completion_tokens: 1}
      })
    end)

    run_opts = [
      workspace_path: home,
      working_directory: home,
      workspace_id: "default",
      model: "step-5-preview",
      provider: AdvisorSwitchProvider,
      provider_config: %{provider_key: "stepfun", notify: self()},
      tools: [Handbean.Tool.Builtin.Read],
      allowed_tools: ["read"],
      middleware: [],
      mcp: false,
      source: :cli,
      system_prompt: "parent",
      max_turns: 4
    ]

    assert {:ok, %{run_pid: runner, run_id: run_id}} =
             Coordinator.start_run(sid, "start", run_opts)

    assert_receive {:advisor_switch_request, "step-5-preview", _, _, task}, 2_000
    assert {:ok, pin} = Handbean.Agent.Advisor.validate_start(home, run_opts)
    config = Config.from_opts(Keyword.put(run_opts, :advisor, pin))

    context = %{
      conversation_id: sid,
      workspace_id: "default",
      run_id: run_id,
      runner_pid: runner,
      tool_call_id: "consult",
      working_directory: home,
      tool_timeout: 60_000,
      authorized_tools: ["read"],
      delegation_config: config
    }

    consult =
      Task.async(fn ->
        Handbean.Tool.Builtin.Advisor.execute(%{"question" => "Review?"}, context)
      end)

    assert_receive {:advisor_provider_request, _}, 2_000
    assert {:ok, _, _} = Task.await(consult, 5_000)

    delegation =
      Task.async(fn ->
        Handbean.Tool.Builtin.Task.execute(
          %{
            "task" => "Review the proposed approach",
            "criteria" => "Identify the highest-risk assumption",
            "subagent_type" => "advisor",
            "background" => false
          },
          context
        )
      end)

    assert_receive {:advisor_provider_request, body}, 2_000
    assert body =~ "Review the proposed approach"
    assert body =~ "Identify the highest-risk assumption"
    assert {:ok, _, %{child_conversation_id: child}} = Task.await(delegation, 5_000)

    assert {:ok, _, _} =
             Handbean.Tool.Builtin.TaskStatus.execute(
               %{"action" => "get", "child_conversation_id" => child},
               context
             )

    assert {:ok, %{status: :accepted}} =
             Runner.request_model_switch(sid, run_id, %{
               model_ref: "stepfun/step-router-v1",
               expected_revision: 0,
               run_opts: [
                 model: "step-router-v1",
                 selected_model: "stepfun/step-router-v1",
                 provider: AdvisorSwitchProvider,
                 provider_config: %{provider_key: "stepfun", notify: self()}
               ]
             })

    send(task, :advance)
    assert_receive {:advisor_switch_request, "step-router-v1", _, _, ^task}, 2_000

    current =
      Config.reconfigure_model(config,
        model: "step-router-v1",
        provider: AdvisorSwitchProvider,
        provider_config: %{provider_key: "stepfun", notify: self()}
      )

    # A changed configured pin must not replace the old child's actual model.
    current = %{
      current
      | advisor: %{
          provider_id: "different",
          model_id: "model",
          composite_id: "different/model",
          available: true
        }
    }

    current_context = %{context | delegation_config: current}

    for action <- ["message", "resume"] do
      assert {:error, reason} =
               Handbean.Tool.Builtin.TaskStatus.execute(
                 %{
                   "action" => action,
                   "child_conversation_id" => child,
                   "message" => "Review again"
                 },
                 current_context
               )

      assert reason =~ "same model"
    end

    refute_receive {:advisor_provider_request, _}, 100

    assert {:ok, report, _} =
             Handbean.Tool.Builtin.TaskStatus.execute(
               %{"action" => "get", "child_conversation_id" => child},
               current_context
             )

    assert report =~ "Prior advisor report"

    assert {:error, _} =
             Handbean.Tool.Builtin.TaskStatus.execute(
               %{"action" => "message", "child_conversation_id" => child, "message" => "Review"},
               %{current_context | run_id: "forged"}
             )

    assert {:ok, _} =
             Handbean.Agent.Delegation.message(sid, child, "User follow-up", source: :web)

    assert_receive {:advisor_provider_request, _}, 2_000

    assert_eventually(fn ->
      assert {:ok, %{status: status}} = Handbean.Agent.Delegation.status(sid, :get, child)
      assert status in [:completed, "completed"]
    end)

    assert {:ok, %{status: :accepted}} =
             Runner.request_model_switch(sid, run_id, %{
               model_ref: "stepfun/step-5-preview",
               expected_revision: 1,
               run_opts: [
                 model: "step-5-preview",
                 selected_model: "stepfun/step-5-preview",
                 provider: AdvisorSwitchProvider,
                 provider_config: %{provider_key: "stepfun", notify: self()}
               ]
             })

    send(task, :advance)
    assert_receive {:advisor_switch_request, "step-5-preview", _, _, ^task}, 2_000

    restored =
      Config.reconfigure_model(current,
        model: "step-5-preview",
        provider: AdvisorSwitchProvider,
        provider_config: %{provider_key: "stepfun", notify: self()}
      )

    assert {:ok, response, _} =
             Handbean.Tool.Builtin.TaskStatus.execute(
               %{
                 "action" => "message",
                 "child_conversation_id" => child,
                 "message" => "Review the revision"
               },
               %{context | delegation_config: restored}
             )

    assert response =~ child
    assert_receive {:advisor_provider_request, _}, 2_000
    assert_receive {:advisor_follow_up_waiting, provider_task}, 2_000

    assert {:ok, %{child_run_id: child_run_id}} =
             Handbean.Agent.Delegation.status(sid, :get, child)

    assert is_binary(child_run_id)
    # Finish the exercised follow-up before the test transaction ends.
    assert {:ok, %{status: :cancelled}} = Handbean.Agent.Delegation.status(sid, :cancel, child)
    send(provider_task, :finish_advisor_follow_up)

    assert_eventually(fn ->
      assert {:ok, %{status: status}} = Handbean.Agent.Delegation.status(sid, :get, child)
      assert status in [:cancelled, "cancelled"]
    end)

    sync_runtime_observers!()
    send(task, :finish)
    assert_eventually(fn -> refute Process.alive?(runner) end)
  end

  test "run options read the durable model revision instead of stale caller reasoning", %{
    sid: sid
  } do
    assert {:ok, persisted} =
             Handbean.ConversationStore.update_model_selection(sid, "sol/ref", nil, 0)

    stale_opts =
      opts(BoundaryProvider)
      |> Keyword.put(:reasoning_level, "high")
      |> Keyword.put(:chat_scope, :free)

    run_opts = Handbean.Agent.Coordinator.RunOptions.build(sid, stale_opts)
    assert run_opts[:selected_model] == "sol/ref"
    assert run_opts[:reasoning_level] == nil
    assert run_opts[:model_selection_revision] == 1
    assert persisted["model_selection_revision"] == 1
  end

  test "switch keeps the in-flight request and applies to the next provider request", %{sid: sid} do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(BoundaryProvider))
    assert_receive {:model_switch_provider_request, "sol", "sol-model", task}, 2_000

    assert {:ok, %{run_id: run_id}} = Runner.status(sid)
    assert {:ok, %{status: :accepted, revision: 1}} = request_switch(sid, run_id, "grok")

    assert {:ok,
            %{
              run_pid: ^runner,
              run_id: ^run_id,
              active_model: %{model: "sol-model"},
              pending_model_switch: %{model: "grok-model", revision: 1}
            }} = Runner.status(sid)

    send(task, :continue)

    assert_receive {:model_switch_provider_request, "grok", "grok-model", same_task}, 2_000
    assert same_task == task

    assert {:ok, %{run_pid: ^runner, run_id: ^run_id, active_model: %{model: "grok-model"}}} =
             Runner.status(sid)

    send(same_task, :finish)

    assert_eventually(fn ->
      assert {:ok, %{turns: turns}} =
               Handbean.ConversationStore.trajectory_snapshot(sid, limit: 100)

      assert Enum.map(turns, &{&1.number, &1.model, &1.config_revision}) == [
               {1, "sol-model", 0},
               {2, "grok-model", 1}
             ]

      refute Process.alive?(runner)
    end)
  end

  test "all retries of one logical request retain the original model", %{sid: sid} do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(RetryProvider))
    assert_receive {:model_switch_retry_request, 1, "sol", "sol-model"}, 2_000

    assert {:ok, %{run_id: run_id}} = Runner.status(sid)
    assert {:ok, %{status: :accepted}} = request_switch(sid, run_id, "grok")

    assert_receive {:model_switch_retry_request, 2, "sol", "sol-model"}, 2_000

    assert_eventually(fn ->
      refute Process.alive?(runner)
    end)
  end

  test "a blocked Session cannot block switch commit or the next request", %{sid: sid} do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(BoundaryProvider))
    assert_receive {:model_switch_provider_request, "sol", "sol-model", task}, 2_000
    assert {:ok, %{run_id: run_id}} = Runner.status(sid)

    session = Session.whereis(sid)
    :ok = :sys.suspend(session)

    on_exit(fn ->
      if Process.alive?(session), do: :sys.resume(session)
    end)

    assert {:ok, %{revision: 1}} = request_switch(sid, run_id, "grok")
    send(task, :continue)

    assert_receive {:model_switch_provider_request, "grok", "grok-model", same_task}, 2_000
    assert same_task == task

    :ok = :sys.resume(session)
    send(same_task, :finish)
    assert_eventually(fn -> refute Process.alive?(runner) end)
  end

  test "session recovery restores the Runner-owned pending switch", %{sid: sid} do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(BoundaryProvider))
    assert_receive {:model_switch_provider_request, "sol", "sol-model", task}, 2_000
    assert {:ok, %{run_id: run_id}} = Runner.status(sid)
    assert {:ok, %{revision: 1}} = request_switch(sid, run_id, "grok")

    session = Session.whereis(sid)
    monitor = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^session, :killed}, 2_000
    assert {:ok, recovered} = Session.start_or_get(session_id: sid, model: "unknown")
    assert recovered != session

    assert_eventually(fn ->
      assert %{meta: %{pending_model: %{model: "grok-model", revision: 1}}} =
               Session.snapshot(sid)
    end)

    send(task, :continue)
    assert_receive {:model_switch_provider_request, "grok", "grok-model", same_task}, 2_000
    send(same_task, :finish)
    assert_eventually(fn -> refute Process.alive?(runner) end)
  end

  test "latest accepted revision wins and stale run ids are rejected", %{sid: sid} do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(BoundaryProvider))
    assert_receive {:model_switch_provider_request, "sol", "sol-model", task}, 2_000
    assert {:ok, %{run_id: run_id}} = Runner.status(sid)

    assert {:error, :run_id_required} = request_switch(sid, nil, "grok")
    assert {:error, {:run_mismatch, ^run_id}} = request_switch(sid, "stale-run", "grok")
    assert {:ok, %{revision: 1}} = request_switch(sid, run_id, "grok")
    assert {:ok, %{revision: 2}} = request_switch(sid, run_id, "opus")

    assert {:ok,
            %{
              "selected_model" => "opus/ref",
              "selected_reasoning_level" => "high"
            }} = Handbean.ConversationStore.get_metadata(sid)

    send(task, :continue)
    assert_receive {:model_switch_provider_request, "opus", "opus-model", same_task}, 2_000
    assert same_task == task

    assert {:ok, %{run_pid: ^runner, run_id: ^run_id, active_model: %{model: "opus-model"}}} =
             Runner.status(sid)

    send(same_task, :finish)
    assert_eventually(fn -> refute Process.alive?(runner) end)
  end

  test "a switch that fails at the provider boundary rolls durable selection back to active", %{
    sid: sid
  } do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(BoundaryProvider))
    assert_receive {:model_switch_provider_request, "sol", "sol-model", task}, 2_000
    assert {:ok, %{run_id: run_id}} = Runner.status(sid)

    assert {:ok, %{status: :accepted, revision: 1}} =
             Runner.request_model_switch(sid, run_id, %{
               model_ref: "invalid/ref",
               reasoning_level: "high",
               expected_revision: 0,
               run_opts: [
                 selected_model: "invalid/ref",
                 model: "invalid-model",
                 reasoning_level: "high",
                 provider: InvalidSwitchProvider,
                 provider_config: %{provider: "invalid"}
               ]
             })

    assert {:ok, %{"selected_model" => "invalid/ref"}} =
             Handbean.ConversationStore.get_metadata(sid)

    monitor = Process.monitor(runner)
    send(task, :continue)

    assert_eventually(fn ->
      assert {:ok,
              %{
                "selected_model" => "sol/ref",
                "selected_reasoning_level" => "medium"
              }} = Handbean.ConversationStore.get_metadata(sid)
    end)

    assert_receive {:DOWN, ^monitor, :process, ^runner, _reason}, 2_000
  end

  test "stale selection revisions cannot cancel a newer persisted switch", %{sid: sid} do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(BoundaryProvider))
    assert_receive {:model_switch_provider_request, "sol", "sol-model", task}, 2_000
    assert {:ok, %{run_id: run_id}} = Runner.status(sid)

    assert {:ok, %{status: :accepted, revision: 1}} =
             Runner.request_model_switch(sid, run_id, %{
               model_ref: "grok/ref",
               reasoning_level: "high",
               expected_revision: 0,
               run_opts: [
                 selected_model: "grok/ref",
                 model: "grok-model",
                 reasoning_level: "high",
                 provider: BoundaryProvider,
                 provider_config: %{notify: self(), label: "grok"}
               ]
             })

    assert {:error, {:stale_model_selection, 1}} =
             Runner.request_model_switch(sid, run_id, %{
               model_ref: "sol/ref",
               reasoning_level: "medium",
               expected_revision: 0,
               run_opts: opts(BoundaryProvider)
             })

    assert {:ok, %{pending_model_switch: %{model_ref: "grok/ref", revision: 1}}} =
             Runner.status(sid)

    assert {:ok,
            %{
              "selected_model" => "grok/ref",
              "selected_reasoning_level" => "high"
            }} = Handbean.ConversationStore.get_metadata(sid)

    monitor = Process.monitor(runner)
    send(task, :continue)
    assert_receive {:model_switch_provider_request, "grok", "grok-model", ^task}, 2_000
    send(task, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^runner, _reason}, 2_000
  end

  test "selecting the active model cancels a pending switch before the next request", %{sid: sid} do
    assert {:ok, %{run_pid: runner}} = Coordinator.start_run(sid, "start", opts(BoundaryProvider))
    assert_receive {:model_switch_provider_request, "sol", "sol-model", task}, 2_000
    assert {:ok, %{run_id: run_id}} = Runner.status(sid)
    assert {:ok, %{status: :accepted, revision: 1}} = request_switch(sid, run_id, "grok")

    assert {:ok, %{status: :cancelled, revision: 2}} =
             Runner.request_model_switch(sid, run_id, %{
               model_ref: "sol/ref",
               reasoning_level: "medium",
               run_opts: opts(BoundaryProvider)
             })

    assert {:ok,
            %{
              active_model: %{model: "sol-model", reasoning_level: "medium"},
              pending_model_switch: nil,
              model_switch_revision: 2
            }} = Runner.status(sid)

    monitor = Process.monitor(runner)
    send(task, :continue)
    assert_receive {:model_switch_provider_request, "sol", "sol-model", ^task}, 2_000
    send(task, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^runner, _reason}, 2_000
  end

  defp stop_search_index!(workspace) do
    watcher = Process.whereis(Handbean.Search.Watcher)
    state = :sys.get_state(watcher)

    case state.workspaces[Path.expand(workspace)] do
      %{index: index} ->
        assert :ok = Handbean.Search.await(index, 5_000)

        assert_eventually(fn ->
          entry = :sys.get_state(watcher).workspaces[Path.expand(workspace)]
          assert entry.git_pid == nil
          assert entry.timer == nil
        end)

        GenServer.stop(index, :normal)

        assert_eventually(fn ->
          refute Map.has_key?(:sys.get_state(watcher).workspaces, Path.expand(workspace))
        end)

      nil ->
        :ok
    end
  end

  defp opts(provider) do
    [
      workspace_path: File.cwd!(),
      working_directory: File.cwd!(),
      selected_model: "sol/ref",
      model: "sol-model",
      reasoning_level: "medium",
      provider: provider,
      provider_config: %{
        notify: self(),
        label: "sol",
        retry: %{max_retries: 1, base_delay_ms: 100}
      },
      context: %{preserved: true},
      system_prompt: "runtime-marker",
      allowed_tools: ["read"],
      tools: [],
      permission_mode: :yolo,
      source: :cli,
      streaming: false,
      max_turns: 3
    ]
  end

  defp request_switch(sid, run_id, label) do
    Runner.request_model_switch(sid, run_id, %{
      model_ref: "#{label}/ref",
      reasoning_level: "high",
      run_opts: [
        selected_model: "#{label}/ref",
        model: "#{label}-model",
        reasoning_level: "high",
        provider: BoundaryProvider,
        provider_config: %{notify: self(), label: label}
      ]
    })
  end

  defp assert_eventually(fun, attempts \\ 100)
  defp assert_eventually(fun, 0), do: fun.()

  defp assert_eventually(fun, attempts) do
    fun.()
  rescue
    ExUnit.AssertionError ->
      Process.sleep(20)
      assert_eventually(fun, attempts - 1)
  end
end

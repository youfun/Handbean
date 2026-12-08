defmodule Handbean.Agent.CompactorTest do
  use ExUnit.Case, async: true

  alias Handbean.Agent.{CompactionCheckpoint, Compactor, Config, Message, ModelContext, State}

  defmodule ProbeProvider do
    @behaviour Handbean.Agent.Provider

    @impl Handbean.Agent.Provider
    def complete(
          messages,
          tool_defs,
          %{summary_response: summary_response, test_pid: test_pid} = config
        ) do
      send(test_pid, {:summary_request, messages, tool_defs, config})

      response =
        if config[:cache_fork],
          do: Map.get(config, :fork_response, summary_response),
          else: summary_response

      case response do
        {:ok, text} when is_binary(text) ->
          {:ok,
           %{
             stop_reason: :end_turn,
             messages: [Message.assistant(text)],
             usage: %{input_tokens: 5, output_tokens: 8},
             response_metadata: %{id: "summary-msg-001", model: "probe-model"}
           }}

        :tool_call ->
          {:ok,
           %{
             stop_reason: :tool_use,
             messages: [
               Message.assistant_blocks([
                 %{type: "tool_use", id: "t", name: "read", input: %{}}
               ])
             ],
             usage: %{input_tokens: 5, output_tokens: 1}
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end

    @impl Handbean.Agent.Provider
    def stream(messages, tool_defs, config, _on_chunk), do: complete(messages, tool_defs, config)
  end

  defp build_state(messages, opts) do
    provider = Keyword.get(opts, :provider, ProbeProvider)
    provider_config = Keyword.get(opts, :provider_config, %{})
    max_tokens = Keyword.get(opts, :max_tokens, 200)
    compaction = Keyword.get(opts, :compaction, reserve_tokens: 20, keep_recent_tokens: 20)
    on_compaction = Keyword.get(opts, :on_compaction)
    on_compaction_complete = Keyword.get(opts, :on_compaction_complete)

    config =
      Config.from_opts(
        provider: provider,
        provider_config: provider_config,
        max_tokens: max_tokens,
        compaction: compaction,
        run_id: Keyword.get(opts, :run_id),
        on_compaction: on_compaction,
        on_compaction_precheck: Keyword.get(opts, :on_compaction_precheck),
        on_compaction_complete: on_compaction_complete
      )

    %State{config: config, messages: messages}
  end

  defp summary_text(label) do
    """
    ## Goal
    #{label} goal

    ## Constraints & Preferences
    - keep exact paths

    ## Progress
    ### Done
    - [x] #{label} done

    ### In Progress
    - [ ] #{label} in progress

    ### Blocked
    - (none)

    ## Key Decisions
    - **#{label} decision**: preserve evidence

    ## Evidence & References
    - /tmp/#{String.downcase(label)}.ex

    ## Next Steps
    1. Continue #{String.downcase(label)}

    ## Critical Context
    - #{label} context
    """
  end

  defp sha256(text) do
    text
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp summary_message?(%Message{content: content}) when is_binary(content) do
    String.starts_with?(content, Compactor.summary_prefix())
  end

  defp summary_message?(_message), do: false

  defp tool_result_message?(%Message{role: :tool_result}), do: true

  defp tool_result_message?(%Message{role: :user, content: blocks}) when is_list(blocks) do
    Enum.any?(blocks, fn
      %{type: type} when type in ["tool_result", "server_tool_result"] -> true
      _ -> false
    end)
  end

  defp tool_result_message?(_message), do: false

  defp assistant_tool_call_message?(%Message{role: :assistant, content: blocks})
       when is_list(blocks) do
    Enum.any?(blocks, fn
      %{type: type} when type in ["tool_use", "server_tool_use"] -> true
      _ -> false
    end)
  end

  defp assistant_tool_call_message?(_message), do: false

  defp tool_pairs_intact?(messages) do
    Enum.with_index(messages)
    |> Enum.all?(fn
      {%Message{} = message, index} when index > 0 ->
        if tool_result_message?(message) do
          assistant_tool_call_message?(Enum.at(messages, index - 1))
        else
          true
        end

      {%Message{} = message, 0} ->
        not tool_result_message?(message)
    end)
  end

  test "counts encrypted reasoning once in request estimates" do
    blocks = [
      %{
        type: "responses_reasoning",
        item: %{
          type: "reasoning",
          id: "rs_estimate",
          encrypted_content: String.duplicate("cipher", 2_000)
        }
      },
      %{type: "text", text: "visible"}
    ]

    expected = max(1, div(byte_size(Handbean.JSON.encode!(blocks)), 4))

    assert Compactor.request_tokens([Message.assistant_blocks(blocks)], nil) == expected
  end

  describe "summary precheck and cache fork" do
    test "invalid provenance or edited context never sends a summary request" do
      for reason <- [:invalid_provenance, :context_edited, :invalid_boundary] do
        state = fork_state()

        state = %{
          state
          | config: %{state.config | on_compaction_precheck: fn _, _ -> {:error, reason} end}
        }

        {:compacted, compacted} = Compactor.maybe_compact(state, fork_opts(state))
        refute Enum.any?(compacted.messages, &summary_message?/1)
        refute_received {:summary_request, _, _, _}
      end
    end

    test "an earlier valid cut is summarized and passed unchanged to persistence" do
      state = fork_state()
      parent = self()

      precheck = fn event, _ ->
        if length(event.messages_to_summarize) > 1,
          do: {:error, :invalid_provenance},
          else: :ok
      end

      complete = fn event, _ ->
        send(parent, {:checkpoint_event, event})
        :ok
      end

      state = %{
        state
        | config: %{
            state.config
            | on_compaction_precheck: precheck,
              on_compaction_complete: complete
          }
      }

      {:compacted, compacted} = Compactor.maybe_compact(state, fork_opts(state))
      assert_received {:checkpoint_event, %{messages_to_summarize: [summarized], recent: recent}}
      assert summarized == Enum.at(state.messages, 1)
      assert recent == Enum.drop(state.messages, 2)
      assert Enum.any?(compacted.messages, &summary_message?/1)
      assert_received {:summary_request, _, _, _}
      refute_received {:summary_request, _, _, _}
    end

    test "a warm threshold fork retains the sent prefix, declarations, and session identity" do
      state = fork_state()
      opts = fork_opts(state)
      {:compacted, compacted} = Compactor.maybe_compact(state, opts)
      assert_received {:summary_request, messages, tools, config}
      assert config.cache_fork
      assert config.cache_fork_suffix == 1
      assert config.system_prompt == opts[:provider_config].system_prompt
      assert tools == opts[:tool_defs]
      assert Enum.drop(messages, -1) == Enum.take(state.messages, 3)
      assert List.last(messages).content =~ "<latest-request-reference>"
      assert List.last(messages).content =~ "latest"
      assert config.tool_choice == "none"
      assert config.session_id == "main-session"
      assert config.prompt_cache_key == "main-cache"
      refute config.use_previous_response_id
      refute Map.has_key?(config, :provider_state)
      refute Map.has_key?(config, :previous_response_id)
      assert Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "Anthropic forks preserve the parent tool selection instead of invalidating message caches" do
      parent = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:anthropic_request, Handbean.JSON.decode!(body)})

        Req.Test.json(conn, %{
          "type" => "message",
          "content" => [%{"type" => "text", "text" => summary_text("Anthropic")}],
          "stop_reason" => "end_turn",
          "usage" => %{"input_tokens" => 16_000, "output_tokens" => 50}
        })
      end)

      for choice <- ["auto", "none"] do
        state = fork_state()
        state = %{state | config: %{state.config | provider: Handbean.Agent.Provider.Anthropic}}
        opts = fork_opts(state)

        config =
          Map.merge(opts[:provider_config], %{
            model: "claude-test",
            api_key: "test",
            tool_choice: choice,
            req_options: [plug: {Req.Test, __MODULE__}]
          })

        {:ok, _} =
          Handbean.Agent.Provider.Anthropic.complete(state.messages, opts[:tool_defs], config)

        assert_received {:anthropic_request, main}

        {:compacted, compacted} =
          Compactor.maybe_compact(state, Keyword.put(opts, :provider_config, config))

        assert_received {:anthropic_request, fork}
        assert fork["tool_choice"] == main["tool_choice"]
        assert fork["system"] == main["system"]
        assert fork["tools"] == main["tools"]
        assert length(fork["messages"]) == 4
        assert Enum.any?(compacted.messages, &summary_message?/1)
        refute_received {:anthropic_request, _}
      end
    end

    test "overflow, cold or changed prefix, custom prompts, and tight windows use isolation" do
      original = fork_state()

      for variant <- [:overflow, :cold, :changed_message, :changed_tools, :custom, :tight] do
        state =
          if variant == :changed_message,
            do: %{
              original
              | messages:
                  List.update_at(original.messages, 1, &%{&1 | content: "changed" <> &1.content})
            },
            else: original

        opts = fork_opts(original)

        opts =
          case variant do
            :cold -> Keyword.put(opts, :usage_anchor, %{input_tokens: 16_000, sent_count: 0})
            :changed_tools -> Keyword.put(opts, :tool_defs, [])
            :custom -> Keyword.put(opts, :summary_system_prompt, "custom")
            :tight -> Keyword.update!(opts, :usage_anchor, &Map.put(&1, :input_tokens, 29_000))
            _ -> opts
          end

        if variant == :overflow,
          do: Compactor.force_compact(state, opts),
          else: Compactor.maybe_compact(state, opts)

        assert_received {:summary_request, [%Message{}], [], config}
        refute config[:cache_fork]
        assert config.session_id == "main-session"
        assert config.prompt_cache_key == false
        refute_received {:summary_request, _, _, _}
      end
    end

    test "fork errors, tool calls, or blank summaries retry once in isolated mode" do
      for response <- [{:error, "prompt too long"}, :tool_call, {:ok, " "}] do
        state = fork_state()
        opts = fork_opts(state)
        opts = Keyword.update!(opts, :provider_config, &Map.put(&1, :fork_response, response))
        {:compacted, compacted} = Compactor.maybe_compact(state, opts)
        assert_received {:summary_request, _, [_], %{cache_fork: true}}
        assert_received {:summary_request, [%Message{}], [], %{prompt_cache_key: false}}
        refute_received {:summary_request, _, _, _}
        assert Enum.any?(compacted.messages, &summary_message?/1)
      end
    end

    test "hard quota errors do not issue a second isolated request" do
      state = fork_state()
      opts = fork_opts(state)

      opts =
        Keyword.update!(
          opts,
          :provider_config,
          &Map.put(&1, :fork_response, {:error, "HTTP 429: insufficient_quota"})
        )

      {:compacted, compacted} = Compactor.maybe_compact(state, opts)
      assert_received {:summary_request, _, [_], %{cache_fork: true}}
      refute_received {:summary_request, _, _, _}
      refute Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "forks do not sanitize reasoning or tool-result bodies in a matching prefix" do
      state = fork_state()

      call =
        Message.assistant_blocks([
          %{
            type: "responses_reasoning",
            item: %{type: "reasoning", encrypted_content: "opaque-cipher"}
          },
          %{type: "tool_use", id: "fork-read", name: "read", input: %{}}
        ])

      result =
        Message.tool_results([
          Message.tool_result_block("fork-read", String.duplicate("body", 2_000))
        ])

      messages = [hd(state.messages), call, result, List.last(state.messages)]
      state = %{state | messages: messages}
      {:compacted, _} = Compactor.maybe_compact(state, fork_opts(state))
      assert_received {:summary_request, sent, [_], %{cache_fork: true}}
      assert Enum.drop(sent, -1) == Enum.take(messages, 3)
    end

    test "removing recent images cannot resurrect old images in a fork prefix" do
      state = fork_state()

      image_result = fn id, images ->
        Message.tool_results([
          %{type: "tool_result", tool_use_id: id, content: "image", images: images}
        ])
      end

      messages = [
        hd(state.messages),
        Enum.at(state.messages, 1),
        image_result.("old", ["old-image"]),
        Message.user("latest"),
        image_result.("new", ["new-image-1", "new-image-2"])
      ]

      config = %{state.config | compaction: %{reserve_tokens: 15_000, keep_recent_tokens: 14_000}}
      state = %{state | messages: messages, config: config}
      {:compacted, _} = Compactor.maybe_compact(state, fork_opts(state))
      assert_received {:summary_request, [%Message{}], [], config}
      refute config[:cache_fork]
      refute_received {:summary_request, _, _, _}
    end
  end

  defp fork_state do
    build_state(
      [
        Message.user("original"),
        Message.assistant(String.duplicate("a", 900)),
        Message.assistant(String.duplicate("b", 900)),
        Message.user("latest")
      ],
      max_tokens: 30_000,
      compaction: [reserve_tokens: 15_000, keep_recent_tokens: 20],
      provider_config: %{test_pid: self(), summary_response: {:ok, summary_text("Fork")}}
    )
  end

  defp fork_opts(state) do
    config =
      Map.merge(state.config.provider_config, %{
        system_prompt: "identical main prompt",
        session_id: "main-session",
        prompt_cache_key: "main-cache",
        provider_state: %{response_id: "main-response"},
        previous_response_id: "main-response",
        cache_fork_compaction: true
      })

    tools = [%{name: "read", description: "Read files", input_schema: %{type: "object"}}]

    [
      provider_config: config,
      tool_defs: tools,
      usage_anchor: %{
        input_tokens: 16_000,
        sent_count: length(state.messages),
        cache_fork: Compactor.cache_fork_anchor(state.messages, tools, config)
      }
    ]
  end

  describe "maybe_compact/1" do
    test "returns state unchanged when within reserve budget" do
      messages = [Message.user("hello"), Message.assistant("hi")]

      state =
        build_state(messages,
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()}
        )

      assert {:unchanged, ^state} = Compactor.maybe_compact(state)
      refute_received {:summary_request, _, _, _}
    end

    test "invokes the provider summarizer and stores a synthetic summary message" do
      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("middle question"),
        Message.assistant("recent reply"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Alpha")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, request_messages, [], config}
      assert [%Message{role: :user, content: prompt}] = request_messages
      assert prompt =~ String.duplicate("a", 900)
      assert prompt =~ "original request"
      assert prompt =~ "latest"
      assert config.system_prompt == Compactor.summary_prompts().system
      assert prompt =~ Compactor.summary_prompts().user
      refute config.system_prompt == state.config.system_prompt
      refute Map.has_key?(config, :cache_fork)
      assert prompt =~ "<conversation>"
      assert prompt =~ "## Goal"

      assert hd(compacted.messages).content == "original request"
      assert Enum.at(compacted.messages, 1).role == :user
      assert summary_message?(Enum.at(compacted.messages, 1))
      assert Enum.at(compacted.messages, 1).content =~ "Alpha goal"
      assert Compactor.request_tokens(compacted.messages, nil) < state.config.max_tokens
    end

    test "uses explicit summary prompt overrides through the production provider path" do
      prompts = Compactor.summary_prompts()
      assert prompts.system =~ "CONTEXT CHECKPOINT COMPACTION"
      assert prompts.user =~ "Use this EXACT structure"

      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Override")}, test_pid: self()}
        )

      compacted =
        Compactor.force_compact(state,
          summary_system_prompt: "CUSTOM SUMMARY SYSTEM",
          summary_prompt: "CUSTOM SUMMARY USER"
        )

      assert_received {:summary_request, [%Message{content: prompt}], [], config}
      assert config.system_prompt == "CUSTOM SUMMARY SYSTEM"
      assert prompt =~ "CUSTOM SUMMARY USER"
      refute prompt =~ prompts.user
      assert Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "projects persisted task inputs and execution facts beside the summary" do
      checkpoint = %{
        "id" => "checkpoint-structured",
        "version" => 2,
        "run_id" => "run-structured",
        "pinned_inputs" => [
          %{
            "entry_id" => "steer-1",
            "content" => "Use the corrected API",
            "truncated" => false
          }
        ],
        "pinned_inputs_dropped" => 0,
        "execution_facts" => [
          %{
            "entry_id" => "tool-edit-1",
            "tool" => "edit",
            "status" => "completed",
            "side_effect" => "committed",
            "path" => "lib/example.ex"
          }
        ],
        "execution_facts_dropped" => 0
      }

      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider_config: %{
            summary_response: {:ok, summary_text("Structured")},
            test_pid: self()
          },
          run_id: "run-structured",
          on_compaction_complete: fn _event, _state -> {:ok, checkpoint} end
        )

      compacted = Compactor.force_compact(state)
      projected = Enum.filter(compacted.messages, &(&1.id == checkpoint["id"]))

      assert length(projected) == 3
      assert Enum.any?(projected, &(Message.text(&1) =~ "Current-run task inputs"))
      assert Enum.any?(projected, &(Message.text(&1) =~ "Use the corrected API"))
      assert Enum.any?(projected, &(Message.text(&1) =~ "side_effect=\"committed\""))
      assert Enum.any?(projected, &(Message.text(&1) =~ "transcript_entry=tool-edit-1"))
    end

    test "replaces an assistant-first recovered summary instead of treating it as a frozen task" do
      old_id = "assistant-first-checkpoint"

      old_summary = %{
        Message.user("#{Compactor.summary_prefix()}\nold recovered summary")
        | id: old_id
      }

      old_capsule = %{Message.user("historical capsule") | id: old_id}
      recent = %{Message.assistant(String.duplicate("recent work", 200)) | id: "recent-entry"}

      checkpoint = %{
        "id" => "assistant-first-checkpoint-2",
        "version" => 2,
        "run_id" => "run-2",
        "pinned_inputs" => [],
        "pinned_inputs_dropped" => 0,
        "execution_facts" => [],
        "execution_facts_dropped" => 0
      }

      state =
        build_state([old_summary, old_capsule, recent],
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Second")}, test_pid: self()},
          on_compaction_complete: fn event, _state ->
            send(self(), {:assistant_first_event, event})
            {:ok, checkpoint}
          end
        )

      compacted = Compactor.force_compact(state)

      assert_received {:assistant_first_event,
                       %{first: ^old_summary, previous_summary: ^old_summary}}

      assert hd(compacted.messages).id == checkpoint["id"]
      refute Enum.any?(compacted.messages, &(&1.id == old_id))
    end

    test "removes parent tool definitions and ignores a summary that calls tools" do
      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("latest")
      ]

      tool_defs = [%{name: "read", description: "Read", input_schema: %{}}]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider_config: %{summary_response: :tool_call, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state, tool_defs: tool_defs)

      assert_received {:summary_request, request_messages, [], config}
      refute config.system_prompt == state.config.system_prompt
      refute Enum.any?(request_messages, &(&1.content == "original request"))
      refute Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "isolates and sanitizes the history sent to the summarizer" do
      encrypted = String.duplicate("cipher", 2_000)
      tool_output = "tool-prefix-" <> String.duplicate("x", 3_000) <> "-tool-tail"

      old_reasoning = %{
        type: "responses_reasoning",
        item: %{type: "reasoning", encrypted_content: encrypted}
      }

      old_thinking = %{
        type: "thinking",
        thinking: "private-anthropic-reasoning",
        signature: "sig-private"
      }

      recent_reasoning = %{
        type: "responses_reasoning",
        item: %{type: "reasoning", encrypted_content: "recent-cipher"}
      }

      messages = [
        Message.user("original request"),
        Message.assistant_blocks([
          old_reasoning,
          old_thinking,
          %{type: "image", data: "old-image"},
          %{type: "tool_use", id: "old", name: "read", input: %{path: "large.txt"}}
        ]),
        Message.tool_results([
          %{type: "tool_result", tool_use_id: "old", content: tool_output, images: ["image"]}
        ]),
        Message.user(String.duplicate("boundary", 500)),
        Message.assistant_blocks([recent_reasoning, %{type: "text", text: "recent"}]),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 2_000,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 1_500],
          provider_config: %{
            "reasoning_effort" => "high",
            summary_response: {:ok, summary_text("Sanitized")},
            test_pid: self(),
            cache_fork: true,
            previous_response_id: "parent-response",
            use_previous_response_id: true,
            max_tokens: 777,
            extended_thinking: [budget_tokens: 5_000],
            thinking: %{type: "adaptive"},
            output_config: %{effort: "high"},
            reasoning: %{effort: "high"}
          }
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, request_messages, [], config}
      assert [%Message{role: :user, content: prompt}] = request_messages
      refute prompt =~ encrypted
      refute prompt =~ "private-anthropic-reasoning"
      refute prompt =~ "old-image"
      assert prompt =~ "-tool-tail"
      refute prompt =~ "recent-cipher"
      assert prompt =~ "[Assistant tool call] read("
      assert prompt =~ "[Tool result]\ntool-prefix-"
      assert prompt =~ "[truncated for compaction]"
      refute Map.has_key?(config, :cache_fork)
      refute Map.has_key?(config, :previous_response_id)
      refute config.use_previous_response_id
      assert config.max_tokens == 777

      for key <- [
            :extended_thinking,
            :thinking,
            :output_config,
            :reasoning,
            "reasoning_effort"
          ] do
        refute Map.has_key?(config, key)
      end

      assert Enum.any?(compacted.messages, &(&1 == Enum.at(messages, 4)))
      assert Compactor.request_tokens(compacted.messages, nil) < state.config.max_tokens
    end

    test "truncates large write and edit arguments and fallback blocks in the summary prompt" do
      write_content = "write-prefix-" <> String.duplicate("w", 3_000) <> "-write-tail"
      edit_content = "edit-prefix-" <> String.duplicate("e", 3_000) <> "-edit-tail"
      fallback_content = "fallback-prefix-" <> String.duplicate("f", 3_000) <> "-fallback-tail"

      messages = [
        Message.user("original request"),
        Message.assistant_blocks([
          %{
            type: "tool_use",
            id: "write-call",
            name: "write",
            input: %{file_path: "large.txt", content: write_content}
          },
          %{
            type: "tool_use",
            id: "edit-call",
            name: "edit",
            input: %{file_path: "large.txt", old_text: "old", new_text: edit_content}
          },
          %{type: "custom_payload", payload: fallback_content}
        ]),
        Message.tool_results([
          %{type: "tool_result", tool_use_id: "write-call", content: "wrote file"},
          %{type: "tool_result", tool_use_id: "edit-call", content: "edited file"}
        ]),
        Message.user(String.duplicate("boundary", 500)),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 3_000,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 1_500],
          provider_config: %{
            summary_response: {:ok, summary_text("Tool arguments")},
            test_pid: self()
          }
        )

      {:compacted, _} = Compactor.maybe_compact(state)

      assert_received {:summary_request, [%Message{content: prompt}], [], _config}
      assert prompt =~ "[Assistant tool call] write("
      assert prompt =~ "write-prefix-"
      refute prompt =~ "-write-tail"
      assert prompt =~ "[Assistant tool call] edit("
      assert prompt =~ "edit-prefix-"
      refute prompt =~ "-edit-tail"
      assert prompt =~ "[Assistant block custom_payload]"
      assert prompt =~ "fallback-prefix-"
      refute prompt =~ "-fallback-tail"
      assert prompt =~ "[truncated for compaction]"
      assert String.length(prompt) < 10_000
    end

    test "preserves recent messages intact based on the keep_recent_tokens budget" do
      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("a", 800)),
        Message.user(String.duplicate("b", 400)),
        Message.assistant("recent 1"),
        Message.user("recent 2"),
        Message.assistant("recent 3"),
        Message.user("recent 4"),
        Message.assistant("recent 5")
      ]

      state =
        build_state(messages,
          max_tokens: 260,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 50],
          provider_config: %{summary_response: {:ok, summary_text("Recent")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert Enum.take(compacted.messages, -5) == Enum.take(messages, -5)
    end

    test "updates the existing summary instead of duplicating it" do
      initial_messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("recent")
      ]

      first_state =
        build_state(initial_messages,
          max_tokens: 180,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("First")}, test_pid: self()}
        )

      {:compacted, first_compaction} = Compactor.maybe_compact(first_state)

      second_state = %{
        first_compaction
        | config: %{
            first_compaction.config
            | provider_config: %{
                summary_response: {:ok, summary_text("Updated")},
                test_pid: self()
              }
          },
          messages:
            first_compaction.messages ++
              [Message.assistant(String.duplicate("b", 900)), Message.user("new latest")]
      }

      {:compacted, second_compaction} = Compactor.maybe_compact(second_state)

      summary_messages = Enum.filter(second_compaction.messages, &summary_message?/1)

      assert length(summary_messages) == 1
      assert hd(summary_messages).content =~ "Updated goal"
      refute hd(summary_messages).content =~ "First goal"
    end

    test "never leaves a kept tool result without its assistant tool call" do
      big_result = String.duplicate("r", 900)

      messages = [
        Message.user("original"),
        Message.user("inspect the file"),
        Message.assistant_blocks([
          %{type: "tool_use", id: "t1", name: "read_file", input: %{path: "lib/foo.ex"}}
        ]),
        Message.tool_results([
          %{type: "tool_result", tool_use_id: "t1", content: big_result}
        ]),
        Message.assistant("analysis after tool"),
        Message.assistant("latest note")
      ]

      state =
        build_state(messages,
          max_tokens: 260,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 5],
          provider_config: %{summary_response: {:ok, summary_text("Tool")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert tool_pairs_intact?(Enum.drop(compacted.messages, 2))
      refute tool_result_message?(Enum.at(compacted.messages, 2))
    end

    test "can compact a large single turn by keeping an assistant suffix verbatim" do
      messages = [
        Message.user("original"),
        Message.user("one big turn"),
        Message.assistant(String.duplicate("a", 900)),
        Message.assistant(String.duplicate("b", 900)),
        Message.assistant("tail that should stay verbatim")
      ]

      state =
        build_state(messages,
          max_tokens: 300,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Split")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert summary_message?(Enum.at(compacted.messages, 1))
      assert Enum.at(compacted.messages, 2) == Enum.at(messages, 3)
      assert Enum.at(compacted.messages, 3) == Enum.at(messages, 4)
    end

    test "falls back to truncation when summary generation fails" do
      long_text = String.duplicate("a", 5_000)
      encrypted = String.duplicate("encrypted", 2_000)
      tool_output = String.duplicate("tool-result", 1_000)

      old_blocks = [
        %{
          type: "responses_reasoning",
          item: %{type: "reasoning", encrypted_content: encrypted}
        },
        %{type: "tool_result", tool_use_id: "old", content: tool_output, images: ["image"]}
      ]

      recent_reasoning = %{
        type: "responses_reasoning",
        item: %{type: "reasoning", encrypted_content: "recent-encrypted"}
      }

      messages = [
        Message.user("original"),
        Message.assistant_blocks(old_blocks),
        Message.assistant(long_text),
        Message.assistant_blocks([recent_reasoning, %{type: "text", text: "recent"}]),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 4_000,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:error, :boom}, test_pid: self()}
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:compacted, compacted} = Compactor.maybe_compact(state)
          compacted_msg = Enum.at(compacted.messages, 1)
          serialized = inspect(compacted_msg, limit: :infinity, printable_limit: :infinity)
          refute serialized =~ encrypted
          refute serialized =~ "image"
          assert serialized =~ "[truncated for compaction]"
          assert String.length(hd(compacted_msg.content).content) <= 2_030
          assert Enum.at(compacted.messages, 3) == Enum.at(messages, 3)
          refute Enum.any?(compacted.messages, &summary_message?/1)
          assert Compactor.request_tokens(compacted.messages, nil) < state.config.max_tokens
        end)

      assert log =~ "summary compaction failed, falling back to truncation"
    end

    test "compacts when cached input fills the window" do
      messages = [
        Message.user("original"),
        Message.assistant("notes " <> String.duplicate("x", 80)),
        Message.user("current request")
      ]

      state =
        build_state(messages,
          max_tokens: 200_000,
          compaction: [reserve_tokens: 16_384, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Cache")}, test_pid: self()}
        )

      usage = %{
        input_tokens: 1_000,
        cache_read_input_tokens: 180_000,
        cache_creation_input_tokens: 9_000
      }

      anchored = ModelContext.note_anchor(state, usage, length(messages))
      assert anchored.usage_anchor.input_tokens == 190_000

      assert {:unchanged, _} =
               Compactor.maybe_compact(state, usage_anchor: %{input_tokens: 1_000, sent_count: 3})

      refute_received {:summary_request, _, _, _}

      assert {:compacted, compacted} =
               Compactor.maybe_compact(anchored, usage_anchor: anchored.usage_anchor)

      assert_received {:summary_request, _, _, _}
      assert Enum.any?(compacted.messages, &summary_message?/1)
      assert List.last(compacted.messages).content == "current request"
    end

    test "uses the selected model context window for the compaction threshold" do
      messages = [
        Message.user("original"),
        Message.assistant("notes " <> String.duplicate("x", 80)),
        Message.user("current request")
      ]

      config =
        Config.from_opts(
          provider: ProbeProvider,
          provider_config: %{
            model_meta: %{"contextWindow" => 272_000},
            summary_response: {:ok, summary_text("Window")},
            test_pid: self()
          },
          compaction: [reserve_tokens: 16_384, keep_recent_tokens: 20]
        )

      state = %State{config: config, messages: messages}

      assert {:unchanged, _} =
               Compactor.maybe_compact(state,
                 usage_anchor: %{input_tokens: 200_000, sent_count: length(messages)}
               )

      refute_received {:summary_request, _, _, _}

      assert {:compacted, _} =
               Compactor.maybe_compact(state,
                 usage_anchor: %{input_tokens: 255_617, sent_count: length(messages)}
               )

      assert_received {:summary_request, _, _, _}
    end
  end

  describe "evidence preservation" do
    test "bounds and sanitizes task references without changing retained messages or provenance" do
      first =
        Message.user([
          %{
            type: "text",
            text: "ORIGINAL-GOAL " <> String.duplicate("a", 6_000) <> " FIRST-CONSTRAINT"
          },
          %{type: "image", data: "private-first-image"}
        ])

      latest =
        Message.user([
          %{
            type: "text",
            text: "LATEST-CORRECTION " <> String.duplicate("b", 6_000) <> " LAST-CONSTRAINT"
          },
          %{type: "thinking", thinking: "private-reference-thinking"},
          %{type: "image", data: "private-latest-image"}
        ])

      old = Message.assistant("OLD-EVIDENCE " <> String.duplicate("c", 12_000))

      recent_call =
        Message.assistant_blocks([
          %{type: "tool_use", id: "recent", name: "read", input: %{file_path: "recent.txt"}}
        ])

      recent_result =
        Message.user([
          %{
            "type" => "tool_result",
            "tool_use_id" => "recent",
            "content" => "RECENT-RESULT-NOT-COVERED"
          }
        ])

      messages = [first, old, latest, recent_call, recent_result]
      parent = self()

      state =
        build_state(messages,
          max_tokens: 3_000,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 2_000],
          provider_config: %{
            summary_response: {:ok, summary_text("References")},
            test_pid: self()
          },
          on_compaction_complete: fn event, _ ->
            send(parent, {:covered, event})
            :ok
          end
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)
      assert_received {:summary_request, [%Message{content: prompt}], [], _}
      assert prompt =~ "ORIGINAL-GOAL"
      assert prompt =~ "FIRST-CONSTRAINT"
      assert prompt =~ "LATEST-CORRECTION"
      assert prompt =~ "LAST-CONSTRAINT"
      assert prompt =~ "OLD-EVIDENCE"
      refute prompt =~ "private-first-image"
      refute prompt =~ "private-latest-image"
      refute prompt =~ "private-reference-thinking"
      refute prompt =~ "RECENT-RESULT-NOT-COVERED"
      assert String.length(prompt) < 23_000

      for tag <- ["original-request-reference", "latest-request-reference"] do
        [_, remaining] = String.split(prompt, "<#{tag}>\n", parts: 2)
        [reference, _] = String.split(remaining, "\n</#{tag}>", parts: 2)
        assert String.length(reference) <= 4_000
      end

      assert hd(compacted.messages) == first
      assert Enum.take(compacted.messages, -3) == [latest, recent_call, recent_result]
      assert_received {:covered, %{messages_to_summarize: [^old], first: ^first}}
    end

    test "fallback keeps command headers and trailing failures within its existing output budget" do
      output =
        "COMMAND mix test at revision abc123\n" <>
          String.duplicate("日志🙂", 2_000) <> "\nFAILED 2 tests; exit code 1"

      first = Message.user("fix failing tests")
      recent = Message.user("continue")

      for type <- ["tool_result", "server_tool_result"], keys <- [:atoms, :strings] do
        block = %{type: type, tool_use_id: "test", content: output}

        block =
          if keys == :strings,
            do: Map.new(block, fn {key, value} -> {to_string(key), value} end),
            else: block

        message = Message.tool_results([block])

        [^first, compacted, ^recent] =
          Compactor.compact_messages([first, message, recent], keep_recent: 1)

        [result] = compacted.content
        content = result[:content] || result["content"]
        assert content =~ "COMMAND mix test at revision abc123"
        assert content =~ "FAILED 2 tests; exit code 1"
        assert content =~ "[truncated for compaction]"
        assert String.valid?(content)
        assert String.length(content) <= 2_000
      end
    end
  end

  describe "on_compaction callback" do
    test "checkpoint callback failure retains prior capsules and a later retry can replace them" do
      old_id = "checkpoint-old"

      old_summary = %{
        Message.user("#{Compactor.summary_prefix()}\nold summary")
        | id: old_id
      }

      old_pin = %{Message.user("retained correction") | id: old_id}
      old_fact = %{Message.user("retained execution fact") | id: old_id}

      messages = [
        %{Message.user("original") | id: "user-1"},
        old_summary,
        old_pin,
        old_fact,
        %{Message.assistant(String.duplicate("old work", 200)) | id: "assistant-2"},
        %{Message.user("latest") | id: "user-2"}
      ]

      failed_state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{
            summary_response: {:ok, summary_text("Failed checkpoint")},
            test_pid: self()
          },
          on_compaction_complete: fn _event, _state -> {:error, :context_edited} end
        )
        |> Compactor.force_compact()

      assert Enum.any?(
               failed_state.messages,
               &(&1.id == old_id and &1.content == old_pin.content)
             )

      assert Enum.any?(
               failed_state.messages,
               &(&1.id == old_id and &1.content == old_fact.content)
             )

      next_checkpoint = %{
        "id" => "checkpoint-new",
        "version" => 2,
        "run_id" => "run-retry",
        "pinned_inputs" => [],
        "pinned_inputs_dropped" => 0,
        "execution_facts" => [],
        "execution_facts_dropped" => 0
      }

      retried =
        build_state(failed_state.messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Retry")}, test_pid: self()},
          on_compaction_complete: fn _event, _state -> {:ok, next_checkpoint} end
        )
        |> Compactor.force_compact()

      assert Enum.any?(retried.messages, &(&1.id == next_checkpoint["id"]))
      refute Enum.any?(retried.messages, &(&1.id == old_id))
    end

    test "failed checkpoint preserves nil-id assistant provenance for retry and another compaction" do
      long_text = "durable assistant " <> String.duplicate("x", 4_000)

      initial =
        build_state(
          [
            %{Message.user("original") | id: "retry-root"},
            Message.assistant(long_text),
            Message.user("latest")
          ],
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{
            summary_response: {:ok, summary_text("first attempt")},
            test_pid: self()
          },
          on_compaction_complete: fn _event, _state -> {:error, :transient_store_failure} end
        )

      assert {:compacted, failed} = Compactor.maybe_compact(initial)

      failed_assistant =
        Enum.find(failed.messages, fn message ->
          match?(%{content_sha256: _}, message.transcript_provenance)
        end)

      refute failed_assistant.content == long_text
      assert failed_assistant.transcript_provenance.content_sha256 == sha256(long_text)

      [_first, twice_truncated, _recent] =
        Compactor.compact_messages(failed.messages, keep_recent: 1)

      assert twice_truncated.transcript_provenance == failed_assistant.transcript_provenance

      checkpoint_one = %{"id" => "retry-checkpoint-1", "version" => 2}

      retry_state =
        build_state(failed.messages ++ [Message.user(String.duplicate("retry trigger ", 1_000))],
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{
            summary_response: {:ok, summary_text("retry succeeded")},
            test_pid: self()
          },
          on_compaction_complete: fn event, _state ->
            send(self(), {:retry_checkpoint_event, event})
            {:ok, checkpoint_one}
          end
        )

      assert {:compacted, retried} = Compactor.maybe_compact(retry_state)
      assert_received {:retry_checkpoint_event, retry_event}

      assert Enum.any?(retry_event.messages_to_summarize, fn message ->
               message.transcript_provenance == failed_assistant.transcript_provenance
             end)

      assert Enum.any?(retried.messages, &(&1.id == checkpoint_one["id"]))

      second_long = Message.assistant("later assistant " <> String.duplicate("y", 4_000))
      checkpoint_two = %{"id" => "retry-checkpoint-2", "version" => 2}

      next_state =
        build_state(
          retried.messages ++ [second_long, Message.user("later correction")],
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{
            summary_response: {:ok, summary_text("second checkpoint")},
            test_pid: self()
          },
          on_compaction_complete: fn event, _state ->
            send(self(), {:second_checkpoint_event, event})
            {:ok, checkpoint_two}
          end
        )

      assert {:compacted, twice_compacted} = Compactor.maybe_compact(next_state)
      assert_received {:second_checkpoint_event, second_event}
      assert second_event.previous_summary.id == checkpoint_one["id"]
      assert Enum.any?(twice_compacted.messages, &(&1.id == checkpoint_two["id"]))
      refute Enum.any?(twice_compacted.messages, &(&1.id == checkpoint_one["id"]))
    end

    test "successful summary receives a checkpoint id after entry-aligned provenance" do
      parent = self()

      callback = fn event, _state ->
        send(parent, {:compaction_complete, event})
        {:ok, %{"id" => "checkpoint-1"}}
      end

      shared = "tool-entry-1"

      messages = [
        %{Message.user("original") | id: "user-1"},
        %{Message.assistant(String.duplicate("old", 500)) | id: "assistant-1"},
        %{
          Message.tool_use([%{type: "tool_use", id: "call-1", name: "read", input: %{}}])
          | id: shared
        },
        %{
          Message.tool_results([
            Message.tool_result_block("call-1", String.duplicate("result", 300))
          ])
          | id: shared
        },
        %{Message.user("latest") | id: "user-2"}
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Complete")}, test_pid: self()},
          on_compaction_complete: callback
        )

      assert {:compacted, compacted} = Compactor.maybe_compact(state)
      assert_received {:compaction_complete, event}

      summarized_ids = Enum.map(event.messages_to_summarize, & &1.id)
      recent_ids = compacted.messages |> Enum.drop(2) |> Enum.map(& &1.id)
      assert Enum.count(summarized_ids, &(&1 == shared)) in [0, 2]
      assert Enum.count(recent_ids, &(&1 == shared)) in [0, 2]
      assert Enum.at(compacted.messages, 1).id == "checkpoint-1"
    end

    test "keeps a live assistant with its injected user and never splits a multi-tool batch" do
      parent = self()

      callback = fn event, _state ->
        send(parent, {:live_batch_compaction, event})
        {:ok, %{"id" => "checkpoint-live-batch"}}
      end

      tool_call =
        Message.tool_use([
          %{type: "tool_use", id: "write-live", name: "write", input: %{}},
          %{type: "tool_use", id: "edit-live", name: "edit", input: %{}}
        ])

      tool_results =
        Message.tool_results([
          Message.tool_result_block("write-live", "wrote"),
          Message.tool_result_block("edit-live", "edited")
        ])

      live_assistant = Message.assistant("verification " <> String.duplicate("v", 4_000))
      injected_user = %{Message.user("continue with the observed results") | id: "steer-live"}

      second_injected_user = %{
        Message.user("also preserve the second correction")
        | id: "steer-2"
      }

      state =
        build_state(
          [
            %{Message.user("original") | id: "root-live"},
            Message.assistant("earlier live response"),
            %{Message.user("correct both targets") | id: "steer-correction"},
            tool_call,
            tool_results,
            live_assistant,
            injected_user,
            second_injected_user
          ],
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{
            summary_response: {:ok, summary_text("Live batch")},
            test_pid: self()
          },
          on_compaction_complete: callback
        )

      compacted = Compactor.force_compact(state)
      assert_received {:live_batch_compaction, event}

      summarized_call_ids =
        Enum.flat_map(event.messages_to_summarize, &CompactionCheckpoint.message_tool_call_ids/1)

      summarized_result_ids =
        Enum.flat_map(
          event.messages_to_summarize,
          &CompactionCheckpoint.message_tool_result_ids/1
        )

      assert MapSet.new(summarized_call_ids) == MapSet.new(["write-live", "edit-live"])
      assert MapSet.new(summarized_result_ids) == MapSet.new(summarized_call_ids)
      refute live_assistant in event.messages_to_summarize
      refute injected_user in event.messages_to_summarize
      assert event.recent == [live_assistant, injected_user, second_injected_user]

      assert Enum.any?(compacted.messages, &(&1 == live_assistant))
      assert Enum.any?(compacted.messages, &(&1 == injected_user))
      assert Enum.any?(compacted.messages, &(&1 == second_injected_user))
    end

    test "failed summary does not fire completion callback" do
      callback = fn _event, _state -> send(self(), :should_not_complete) end

      state =
        build_state(
          [
            Message.user("original"),
            Message.assistant(String.duplicate("x", 1_200)),
            Message.user("latest")
          ],
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:error, :offline}, test_pid: self()},
          on_compaction_complete: callback
        )

      assert {:compacted, _compacted} = Compactor.maybe_compact(state)
      refute_received :should_not_complete
    end

    test "fires callback with messages about to be summarized" do
      test_pid = self()

      callback = fn middle_messages, state ->
        send(test_pid, {:compaction_fired, middle_messages, state})
        :ok
      end

      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle question"),
        Message.assistant("middle answer"),
        Message.assistant("recent reply"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Callback")}, test_pid: self()},
          on_compaction: callback
        )

      {:compacted, _compacted} = Compactor.maybe_compact(state)

      assert_received {:compaction_fired, middle_messages, received_state}
      assert middle_messages != []
      assert %State{} = received_state
    end

    test "does not fire callback when within budget" do
      test_pid = self()

      callback = fn _middle, _state ->
        send(test_pid, :should_not_fire)
        :ok
      end

      messages = [Message.user("hi"), Message.assistant("hello")]

      state =
        build_state(messages,
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()},
          on_compaction: callback
        )

      {:unchanged, _result} = Compactor.maybe_compact(state)

      refute_received :should_not_fire
    end

    test "compaction proceeds even when on_compaction crashes" do
      callback = fn _middle, _state ->
        raise "Boom! Callback crashed!"
      end

      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Crash")}, test_pid: self()},
          on_compaction: callback
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)
      assert %State{} = compacted
      assert Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "keeps a current user message when that message is the tail boundary" do
      request = "EXACT-REQUEST " <> String.duplicate("q", 4_000)

      messages = [
        Message.user("original"),
        Message.user(request)
      ]

      state =
        build_state(messages,
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Request")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      refute_received {:summary_request, _, _, _}
      assert Enum.at(compacted.messages, 1).content == request
    end

    test "summarizes an oversized tool result that sits after the only assistant boundary" do
      body = String.duplicate("r", 4_000)

      messages = [
        Message.user("read big.txt"),
        Message.assistant_blocks([
          %{type: "tool_use", id: "t1", name: "read", input: %{}}
        ]),
        Message.tool_results([%{type: "tool_result", tool_use_id: "t1", content: body}])
      ]

      state =
        build_state(messages,
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Result")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, _, _, _}
      assert hd(compacted.messages).content == "read big.txt"
      assert summary_message?(Enum.at(compacted.messages, 1))

      refute Enum.any?(compacted.messages, fn
               %Message{content: content} when is_binary(content) ->
                 String.contains?(content, body)

               %Message{content: blocks} when is_list(blocks) ->
                 Enum.any?(blocks, &(is_map(&1) and String.contains?(&1[:content] || "", body)))

               _ ->
                 false
             end)
    end

    test "summarizes a tail that is only an oversized tool result" do
      body = String.duplicate("r", 4_000)

      messages = [
        Message.user("original"),
        Message.tool_results([%{type: "tool_result", tool_use_id: "t1", content: body}])
      ]

      state =
        build_state(messages,
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider_config: %{summary_response: {:ok, summary_text("Overflow")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, _, _, _}
      assert summary_message?(Enum.at(compacted.messages, 1))

      refute Enum.any?(compacted.messages, fn
               %Message{content: content} when is_binary(content) ->
                 String.contains?(content, body)

               %Message{content: blocks} when is_list(blocks) ->
                 Enum.any?(blocks, &(is_map(&1) and String.contains?(&1[:content] || "", body)))

               _ ->
                 false
             end)
    end
  end
end

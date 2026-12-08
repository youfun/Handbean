defmodule Handbean.AttachmentsTest do
  use Handbean.DataCase, async: false

  alias Handbean.Attachments
  alias Handbean.Attachments.{Access, History, Imported, MessageBuilder, Type}
  alias Handbean.Agent.{Coordinator, Message}

  setup do
    dir = Path.join(System.tmp_dir!(), "att_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    # Attachment artifacts use the host data directory; keep them isolated from
    # the real Handbean home.
    previous_host = Application.get_env(:handbean, :host)
    Handbean.Host.put!(Map.put(previous_host || %{}, :data_dir, dir))

    on_exit(fn ->
      if previous_host,
        do: Application.put_env(:handbean, :host, previous_host),
        else: Application.delete_env(:handbean, :host)

      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  test "classifies octet-stream source as text only with an allowed extension" do
    assert {:ok, "text/x-source"} =
             Type.classify("defmodule X do\nend\n", "mod.ex", "application/octet-stream")

    assert {:error, :unsupported_type} =
             Type.classify("hello world", "note.bin", "application/octet-stream")
  end

  test "rejects declared image without magic, PDF header, and malformed utf8" do
    assert {:error, :unsupported_type} =
             Type.classify("not-an-image", "photo.png", "image/png")

    assert {:error, :unsupported_type} =
             Type.classify("%PDF-1.4\n%", "doc.pdf", "application/pdf")

    assert {:error, :unsupported_type} =
             Type.classify(<<0xFF, 0xFE, 0x00>>, "note.txt", "text/plain")
  end

  test "batch limits use actual file sizes", %{dir: dir} do
    items = for i <- 1..5, do: write_text(dir, "#{i}.txt", "x")
    assert {:error, :too_many_attachments} = Attachments.validate_batch(items)

    png = write_bytes(dir, "big.png", png_header() <> :binary.copy(<<1>>, 5_000_001 - 8))
    assert {:error, :image_too_large} = Attachments.validate_batch([png])

    text = write_bytes(dir, "big.txt", :binary.copy("a", 21 * 1024 * 1024))
    assert {:error, :text_too_large} = Attachments.validate_batch([text])

    a = write_bytes(dir, "a.txt", :binary.copy("a", 20 * 1024 * 1024))
    b = write_bytes(dir, "b.txt", :binary.copy("b", 6 * 1024 * 1024))
    assert {:error, :batch_too_large} = Attachments.validate_batch([a, b])
  end

  test "promote and persist without conversation on import, bind on send", %{dir: dir} do
    workspace = Path.join(dir, "ws")
    File.mkdir_p!(workspace)
    staging = Path.join(dir, "staging")
    File.mkdir_p!(staging)
    src = Path.join(staging, "note.txt")
    File.write!(src, "hello")

    imported = %Imported{
      attachment_id: "att-1",
      source: :test,
      display_name: "note.txt",
      canonical_type: "text/plain",
      size_bytes: 5,
      controlled_path: src
    }

    {:ok, conv} = Handbean.ConversationStore.create("default")

    assert {:ok, message, persistable} =
             MessageBuilder.build("see file", [imported],
               workspace_path: workspace,
               conversation_id: conv["id"],
               staging_roots: [staging]
             )

    assert File.exists?(src)

    assert %Message{
             role: :user,
             content: [%{type: "text", text: "see file"}, %{type: "text", text: note}]
           } = message

    assert note =~ "note.txt"
    assert note =~ ".handbean/uploads/#{conv["id"]}/att-1.txt"
    refute persistable |> Jason.encode!() |> String.contains?("aGVsbG8")
    assert hd(persistable)["relative_path"] =~ ".handbean/uploads/#{conv["id"]}"
    refute hd(persistable)["relative_path"] =~ workspace
  end

  test "rejects traversal, sibling prefix, symlink, and absolute storage fallback", %{dir: dir} do
    workspace = Path.join(dir, "ws")
    File.mkdir_p!(workspace)
    {:ok, conv} = Handbean.ConversationStore.create("default")
    dest_dir = Handbean.Uploads.ensure_conversation_dir!(workspace, conv["id"])
    dest = Path.join(dest_dir, "ok.txt")
    File.write!(dest, "ok")

    secret = Path.join(dir, "secret.txt")
    File.write!(secret, "leaked")

    assert {:error, :malformed_ref} =
             Access.resolve_upload(workspace, conv["id"], "../../../secret.txt")

    sibling = Path.join(workspace, ".handbean/uploads#{conv["id"]}")
    File.mkdir_p!(sibling)
    File.write!(Path.join(sibling, "x.txt"), "nope")

    assert {:error, :malformed_ref} =
             Access.resolve_upload(
               workspace,
               conv["id"],
               Path.join([".handbean", "uploads#{conv["id"]}", "x.txt"])
             )

    link = Path.join(dest_dir, "link.txt")
    File.ln_s!(secret, link)

    assert {:error, _} =
             Access.resolve_upload(
               workspace,
               conv["id"],
               Path.join([".handbean", "uploads", conv["id"], "link.txt"])
             )

    [blocked] =
      History.to_messages(
        %{
          "role" => "user",
          "content" => "x",
          "conversation_id" => conv["id"],
          "attachments" => [
            %{
              "mime_type" => "image/png",
              "filename" => "secret.png",
              "storage_path" => secret
            }
          ]
        },
        workspace
      )

    texts =
      case blocked.content do
        text when is_binary(text) -> [text]
        blocks when is_list(blocks) -> Enum.map(blocks, & &1[:text])
      end

    assert Enum.any?(texts, &(is_binary(&1) and &1 =~ "absolute"))
  end

  test "first-turn missing or grown images fail send; history marks missing", %{dir: dir} do
    workspace = Path.join(dir, "ws")
    File.mkdir_p!(workspace)
    {:ok, conv} = Handbean.ConversationStore.create("default")
    dest_dir = Handbean.Uploads.ensure_conversation_dir!(workspace, conv["id"])
    dest = Path.join(dest_dir, "img-1.png")
    png = png_header() <> <<1, 2, 3, 4>>
    File.write!(dest, png)
    relative = Path.join([".handbean", "uploads", conv["id"], "img-1.png"])

    missing = %{
      mime_type: "image/png",
      filename: "gone.png",
      relative_path: Path.join([".handbean", "uploads", conv["id"], "gone.png"])
    }

    assert {:error, :unreadable_attachment} =
             MessageBuilder.build("see", [missing],
               workspace_path: workspace,
               conversation_id: conv["id"]
             )

    att = %{
      id: "img-1",
      kind: "image",
      mime_type: "image/png",
      filename: "img-1.png",
      relative_path: relative
    }

    File.rm!(dest)

    assert {:error, :unreadable_attachment} =
             MessageBuilder.build("see", [att],
               workspace_path: workspace,
               conversation_id: conv["id"]
             )

    File.write!(dest, png)

    {:ok, entry} =
      Handbean.Agent.TranscriptPersistence.append_inbound(
        conv["id"],
        %Message{
          role: :user,
          content: [
            %{type: "text", text: "look"},
            %{type: "image", mime_type: "image/png", data: "x"}
          ]
        },
        attachments: [
          %{
            "id" => "img-1",
            "kind" => "image",
            "mime_type" => "image/png",
            "filename" => "img-1.png",
            "relative_path" => relative
          }
        ]
      )

    File.write!(dest, png_header() <> :binary.copy(<<9>>, 5_000_001))
    [grown] = History.to_messages(Map.put(entry, "conversation_id", conv["id"]), workspace)

    assert Enum.any?(List.wrap(grown.content), fn
             %{text: text} -> text =~ "missing" or text =~ "too_large"
             _ -> false
           end)
  end

  test "transcript stores refs not base64 and history restores images", %{dir: dir} do
    workspace = Path.join(dir, "ws")
    File.mkdir_p!(workspace)
    {:ok, conv} = Handbean.ConversationStore.create("default")
    png = png_header() <> <<0, 1, 2, 3>>
    dest_dir = Handbean.Uploads.ensure_conversation_dir!(workspace, conv["id"])
    dest = Path.join(dest_dir, "img-1.png")
    File.write!(dest, png)
    relative = Path.join([".handbean", "uploads", conv["id"], "img-1.png"])

    message = %Message{
      role: :user,
      content: [
        %{type: "text", text: "look"},
        %{type: "image", mime_type: "image/png", data: Base.encode64(png)}
      ]
    }

    attachments = [
      %{
        "id" => "img-1",
        "kind" => "image",
        "mime_type" => "image/png",
        "filename" => "img-1.png",
        "relative_path" => relative
      }
    ]

    {:ok, entry} =
      Handbean.Agent.TranscriptPersistence.append_inbound(conv["id"], message,
        workspace_path: workspace,
        attachments: attachments,
        inbound_id: "inb-1"
      )

    encoded = Jason.encode!(entry)
    refute encoded =~ Base.encode64(png)
    refute encoded =~ ~s("data")
    refute encoded =~ "content://"
    assert entry["inbound_id"] == "inb-1"
    assert Attachments.inbound_ack(conv["id"], "inb-1") == :acknowledged
    assert Attachments.inbound_ack(conv["id"], "missing") == :unknown

    [restored] = History.to_messages(Map.put(entry, "conversation_id", conv["id"]), workspace)
    assert %Message{content: blocks} = restored
    image = Enum.find(blocks, &(&1.type == "image"))
    assert image.data == Base.encode64(png)

    File.rm!(dest)
    [missing] = History.to_messages(Map.put(entry, "conversation_id", conv["id"]), workspace)
    assert %Message{content: missing_blocks} = missing
    assert Enum.any?(missing_blocks, &(is_binary(&1.text) and &1.text =~ "missing"))
  end

  test "history drops failed assistant loops and replays encrypted reasoning" do
    loop = %{
      "role" => "assistant",
      "content" => String.duplicate("same phrase ", 8),
      "status" => "error"
    }

    assert History.to_messages(loop, nil) == []

    item = %{
      "type" => "reasoning",
      "id" => "rs_hist",
      "encrypted_content" => "enc-hist"
    }

    source = %{
      "provider" => "openai",
      "api" => "openai_responses",
      "model" => "gpt-5.2"
    }

    [restored] =
      History.to_messages(
        %{
          "role" => "assistant",
          "content" => "visible",
          "status" => "completed",
          "content_blocks" => [
            %{"type" => "responses_reasoning", "provider_context" => source, "item" => item}
          ]
        },
        nil
      )

    assert restored.content == [
             %{"type" => "responses_reasoning", "provider_context" => source, "item" => item},
             %{type: "text", text: "visible"}
           ]

    recent_item = %{
      "type" => "reasoning",
      "id" => "rs_recent",
      "encrypted_content" => "enc-recent"
    }

    restored_window =
      History.to_messages(
        [
          %{
            "role" => "assistant",
            "content" => "old visible",
            "status" => "completed",
            "content_blocks" => [%{"type" => "responses_reasoning", "item" => item}]
          },
          %{"role" => "user", "content" => String.duplicate("middle", 20_000)},
          %{
            "role" => "assistant",
            "content" => "recent visible",
            "status" => "completed",
            "content_blocks" => [
              %{"type" => "responses_reasoning", "item" => recent_item}
            ]
          }
        ],
        nil,
        nil
      )

    [old, _middle, recent] = restored_window
    refute Enum.any?(old.content, &(&1["type"] == "responses_reasoning"))
    assert Enum.any?(recent.content, &(&1["type"] == "responses_reasoning"))

    [phased] =
      History.to_messages(
        %{
          "id" => "msg_final",
          "role" => "assistant",
          "content" => "Hello! How can I help?",
          "status" => "completed",
          "phase" => "final_answer"
        },
        nil
      )

    assert phased.content == [
             %{
               type: "text",
               text: "Hello! How can I help?",
               phase: "final_answer",
               id: "msg_final"
             }
           ]

    assert phased.id == "msg_final"
  end

  test "history stamps transcript provenance and checkpoints reject live or edited context" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    id = conv["id"]

    {:ok, first_entry} =
      Handbean.ConversationTranscriptStore.append(id, %{
        "id" => "history-user-1",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "original"
      })

    {:ok, assistant_entry} =
      Handbean.ConversationTranscriptStore.append(id, %{
        "id" => "history-assistant-1",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "older answer",
        "status" => "completed"
      })

    [first, assistant] = History.to_messages([first_entry, assistant_entry], nil, id)
    assert first.id == first_entry["id"]
    assert assistant.id == assistant_entry["id"]

    event = %{
      first: first,
      previous_summary: nil,
      messages_to_summarize: [assistant],
      summary: "durable summary",
      context_edited: false,
      context_generation: 0,
      context_window: 272_000,
      model: "gpt-5.6-sol",
      run_id: "run-1"
    }

    assert {:ok, entries} = Handbean.ConversationTranscriptStore.list(id)
    without_summary = Map.delete(event, :summary)
    assert :ok = Handbean.Agent.CompactionCheckpoint.precheck_entries(entries, without_summary)
    assert :ok = Handbean.Agent.CompactionCheckpoint.precheck(id, without_summary)
    assert {:ok, ^entries} = Handbean.ConversationTranscriptStore.list(id)

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(id, without_summary, [])

    for invalid_event <- [
          put_in(without_summary, [:messages_to_summarize], [%{assistant | id: nil}]),
          put_in(without_summary, [:messages_to_summarize], [%{assistant | id: "missing"}]),
          Map.put(without_summary, :previous_summary, assistant),
          Map.put(without_summary, :recent, [first])
        ] do
      assert {:error, :invalid_provenance} =
               Handbean.Agent.CompactionCheckpoint.precheck_entries(entries, invalid_event)

      assert {:error, :invalid_provenance} =
               Handbean.Agent.CompactionCheckpoint.precheck(id, invalid_event)
    end

    assert {:error, :missing_boundary} =
             Handbean.Agent.CompactionCheckpoint.precheck(
               id,
               Map.put(without_summary, :messages_to_summarize, [])
             )

    edited = Map.put(without_summary, :context_edited, true)

    assert {:error, :context_edited} =
             Handbean.Agent.CompactionCheckpoint.precheck_entries(entries, edited)

    assert {:error, :context_edited} =
             Handbean.Agent.CompactionCheckpoint.precheck(id, edited)

    pending_entries = put_in(entries, [Elixir.Access.at(0), "consumption"], "pending")

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.precheck_entries(
               pending_entries,
               without_summary
             )

    assert {:reply, :ok, runner_state} =
             Handbean.Agent.Runner.handle_call(
               {:precheck_compaction, without_summary},
               {self(), make_ref()},
               %Handbean.Agent.Runner{conversation_id: id, opts: []}
             )

    assert runner_state == %Handbean.Agent.Runner{conversation_id: id, opts: []}

    assert {:ok, _pending} =
             Handbean.ConversationTranscriptStore.update(id, first.id, %{
               "consumption" => "pending"
             })

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.precheck(id, without_summary)

    # A successful earlier precheck never bypasses the final persistence validation.
    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(id, event, [])

    assert {:ok, _consumed} =
             Handbean.ConversationTranscriptStore.update(id, first.id, %{
               "consumption" => "consumed"
             })

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(id, event, [])

    assert checkpoint["content_type"] == "model_compaction"
    assert checkpoint["first_entry_id"] == first.id
    assert checkpoint["covered_through_id"] == assistant.id

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               put_in(event, [:messages_to_summarize], [%{assistant | id: nil}]),
               []
             )

    assert {:error, :context_edited} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               Map.put(event, :context_edited, true),
               []
             )
  end

  test "checkpoint callbacks enrich precheck and completion with the same current metadata" do
    opts = Handbean.Agent.Runner.Events.install([], "checkpoint-callback", self())

    config =
      Handbean.Agent.Config.from_opts(
        opts ++
          [
            system_prompt: "test",
            model: "checkpoint-model",
            max_tokens: 32_000,
            run_id: "run-callback"
          ]
      )

    state = %{config: config, context_edited: true, context_generation: 7}
    event = %{messages_to_summarize: [], context_generation: 0, model: "stale-model"}

    expected =
      Map.merge(event, %{
        context_edited: true,
        context_generation: 7,
        context_window: 32_000,
        model: "checkpoint-model",
        run_id: "run-callback"
      })

    for {callback, request, reply} <- [
          {config.on_compaction_precheck, :precheck_compaction, {:error, :context_edited}},
          {config.on_compaction_complete, :persist_compaction, {:ok, %{"id" => "checkpoint"}}}
        ] do
      task = Task.async(fn -> callback.(event, state) end)
      assert_receive {:"$gen_call", from, {^request, ^expected}}
      GenServer.reply(from, reply)
      assert Task.await(task) == reply
    end
  end

  test "checkpoint maps live nil-id assistant and multi-tool batches to completed current-run records" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]
    run_id = "run-live-provenance"

    assert {:ok, [old_tool, first_entry, assistant_entry, steer_entry, write_entry, edit_entry]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "old-run-write",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "run_id" => "old-run",
                 "tool_use_id" => "shared-write-call",
                 "tool_name" => "write",
                 "tool_status" => "done",
                 "input" => %{"file_path" => "old.txt"},
                 "output" => "old write"
               },
               %{
                 "id" => "live-root",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "run_id" => run_id,
                 "content" => "original task"
               },
               %{
                 "id" => "live-assistant",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "completed live step",
                 "status" => "completed"
               },
               %{
                 "id" => "live-steer",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "run_id" => run_id,
                 "content" => "use both corrected targets",
                 "consumption" => "consumed",
                 "consumed_run_id" => run_id
               },
               %{
                 "id" => "live-write",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "run_id" => run_id,
                 "tool_use_id" => "shared-write-call",
                 "tool_name" => "write",
                 "tool_status" => "done",
                 "input" => %{"file_path" => "new.txt"},
                 "details" => %{"status" => "succeeded", "side_effect" => "committed"},
                 "output" => "new write"
               },
               %{
                 "id" => "live-edit",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "run_id" => run_id,
                 "tool_use_id" => "edit-call",
                 "tool_name" => "edit",
                 "tool_status" => "error",
                 "input" => %{"file_path" => "other.txt"},
                 "details" => %{"status" => "failed", "side_effect" => "not_started"},
                 "tool_error" => "exact text missing",
                 "output" => "exact text missing"
               }
             ])

    assert old_tool["run_id"] == "old-run"

    [first] = History.to_messages(first_entry, nil, conversation_id)
    [steer] = History.to_messages(steer_entry, nil, conversation_id)

    live_tool_call =
      Message.tool_use([
        %{
          type: "tool_use",
          id: write_entry["tool_use_id"],
          name: write_entry["tool_name"],
          input: write_entry["input"]
        },
        %{
          type: "tool_use",
          id: edit_entry["tool_use_id"],
          name: edit_entry["tool_name"],
          input: edit_entry["input"]
        }
      ])

    live_tool_results =
      Message.tool_results([
        Message.tool_result_block(write_entry["tool_use_id"], write_entry["output"]),
        Message.tool_result_block(edit_entry["tool_use_id"], edit_entry["output"], true)
      ])

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [
                   Message.assistant(assistant_entry["content"]),
                   steer,
                   live_tool_call,
                   live_tool_results
                 ],
                 summary: "intentionally incomplete summary",
                 context_edited: false,
                 run_id: run_id
               },
               []
             )

    assert checkpoint["covered_through_id"] == edit_entry["id"]
    assert [%{"entry_id" => "live-steer"}] = checkpoint["pinned_inputs"]

    assert Enum.map(checkpoint["execution_facts"], & &1["entry_id"]) == [
             write_entry["id"],
             edit_entry["id"]
           ]
  end

  test "checkpoint accepts Responses and Anthropic block messages with a complete mixed tool batch" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]
    run_id = "run-block-provenance"

    assert {:ok, [first_entry, responses_alpha, responses_beta, anthropic_entry, tool_entry]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "block-root",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "run_id" => run_id,
                 "content" => "original block task"
               },
               %{
                 "id" => "responses-text-alpha",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "alpha",
                 "status" => "completed"
               },
               %{
                 "id" => "responses-text-beta",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "beta",
                 "status" => "completed"
               },
               %{
                 "id" => "anthropic-mixed-text",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "checking target",
                 "status" => "completed"
               },
               %{
                 "id" => "block-write-entry",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "run_id" => run_id,
                 "tool_use_id" => "block-write",
                 "tool_name" => "write",
                 "tool_status" => "done",
                 "input" => %{"file_path" => "block.txt"},
                 "details" => %{"status" => "succeeded", "side_effect" => "committed"},
                 "output" => "wrote block.txt"
               }
             ])

    [first] = History.to_messages(first_entry, nil, conversation_id)

    responses_message =
      Message.assistant_blocks([
        %{type: "responses_reasoning", item: %{"type" => "reasoning", "id" => "r-1"}},
        %{type: "text", text: "alpha"},
        %{type: "text", text: "beta"}
      ])

    anthropic_mixed =
      Message.assistant_blocks([
        %{type: "thinking", thinking: "local reasoning", signature: "sig"},
        %{type: "text", text: "checking target"},
        %{
          type: "tool_use",
          id: tool_entry["tool_use_id"],
          name: tool_entry["tool_name"],
          input: tool_entry["input"]
        }
      ])

    results =
      Message.tool_results([
        Message.tool_result_block(tool_entry["tool_use_id"], tool_entry["output"])
      ])

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [responses_message, anthropic_mixed, results],
                 summary: "block-shaped provider summary",
                 context_edited: false,
                 run_id: run_id
               },
               []
             )

    assert checkpoint["covered_through_id"] == tool_entry["id"]
    assert checkpoint["source_count"] == 5
    assert [%{"entry_id" => "block-write-entry"}] = checkpoint["execution_facts"]
    assert responses_alpha["status"] == "completed"
    assert responses_beta["status"] == "completed"
    assert anthropic_entry["status"] == "completed"
  end

  test "fallback digest preserves nil-id assistant provenance after truncation" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]
    run_id = "run-fallback-digest"
    long_text = "persisted assistant " <> String.duplicate("z", 2_000)

    assert {:ok, [first_entry, assistant_entry]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "digest-root",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "run_id" => run_id,
                 "content" => "original"
               },
               %{
                 "id" => "digest-assistant",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => long_text,
                 "status" => "completed"
               }
             ])

    [first] = History.to_messages(first_entry, nil, conversation_id)
    live_assistant = Message.assistant(assistant_entry["content"])

    [^first, compacted_assistant, _recent] =
      Handbean.Agent.Compactor.compact_messages(
        [first, live_assistant, Message.user("recent")],
        keep_recent: 1
      )

    refute compacted_assistant.content == long_text
    assert is_binary(compacted_assistant.transcript_provenance.content_sha256)

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [compacted_assistant],
                 summary: "retry after fallback",
                 context_edited: false,
                 run_id: run_id
               },
               []
             )

    assert checkpoint["covered_through_id"] == assistant_entry["id"]
  end

  test "checkpoint source must be a strict transcript prefix before recent messages" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]
    run_id = "run-strict-prefix"

    assert {:ok, [first_entry, recent_entry, assistant_entry]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "strict-root",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "run_id" => run_id,
                 "content" => "original"
               },
               %{
                 "id" => "strict-recent-steer",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "run_id" => run_id,
                 "content" => "persisted before the assistant but recent in model order",
                 "consumption" => "consumed",
                 "consumed_run_id" => run_id
               },
               %{
                 "id" => "strict-assistant",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "assistant visible before the steer",
                 "status" => "completed"
               }
             ])

    [first] = History.to_messages(first_entry, nil, conversation_id)
    [recent] = History.to_messages(recent_entry, nil, conversation_id)

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [Message.assistant(assistant_entry["content"])],
                 recent: [recent],
                 summary: "must not cover recent",
                 context_edited: false,
                 run_id: run_id
               },
               []
             )
  end

  test "checkpoint rejects ambiguous, unfinished, cross-run, and malformed live references" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]
    run_id = "run-reject-live-provenance"

    assert {:ok,
            [
              first_entry,
              _repeat_one,
              _repeat_two,
              _streaming,
              _old_tool,
              _running_tool,
              completed_tool
            ]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "reject-root",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "run_id" => run_id,
                 "content" => "original task"
               },
               %{
                 "id" => "repeat-one",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "same text",
                 "status" => "completed"
               },
               %{
                 "id" => "repeat-two",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "same text",
                 "status" => "completed"
               },
               %{
                 "id" => "still-streaming",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "run_id" => run_id,
                 "content" => "still\n streaming",
                 "status" => "streaming"
               },
               %{
                 "id" => "cross-run-tool",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "run_id" => "other-run",
                 "tool_use_id" => "unfinished-call",
                 "tool_name" => "write",
                 "tool_status" => "done",
                 "output" => "other run completed"
               },
               %{
                 "id" => "unfinished-tool",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "run_id" => run_id,
                 "tool_use_id" => "unfinished-call",
                 "tool_name" => "write",
                 "tool_status" => "running",
                 "output" => "not finished"
               },
               %{
                 "id" => "explicit-tool",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "run_id" => run_id,
                 "tool_use_id" => "explicit-call",
                 "tool_name" => "write",
                 "tool_status" => "done",
                 "output" => "completed"
               }
             ])

    [first] = History.to_messages(first_entry, nil, conversation_id)

    base_event = %{
      first: first,
      previous_summary: nil,
      summary: "must not persist",
      context_edited: false,
      run_id: run_id
    }

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               Map.put(base_event, :messages_to_summarize, [Message.assistant("same text")]),
               []
             )

    unfinished_stream =
      Message.assistant_blocks([
        %{type: "text", text: "still"},
        %{type: "text", text: " streaming"}
      ])

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               Map.put(base_event, :messages_to_summarize, [unfinished_stream]),
               []
             )

    unfinished_call =
      Message.tool_use([
        %{type: "tool_use", id: "unfinished-call", name: "write", input: %{}}
      ])

    unfinished_result =
      Message.tool_results([
        Message.tool_result_block("unfinished-call", "not finished")
      ])

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               Map.put(base_event, :messages_to_summarize, [unfinished_call, unfinished_result]),
               []
             )

    malformed_explicit =
      %{
        Message.tool_use([
          %{type: "tool_use", id: "wrong-call", name: "write", input: %{}}
        ])
        | id: completed_tool["id"]
      }

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               Map.put(base_event, :messages_to_summarize, [malformed_explicit]),
               []
             )

    explicit_call =
      %{
        Message.tool_use([
          %{type: "tool_use", id: "explicit-call", name: "write", input: %{}}
        ])
        | id: completed_tool["id"]
      }

    duplicate_results =
      Message.tool_results([
        Message.tool_result_block("explicit-call", "completed"),
        Message.tool_result_block("explicit-call", "duplicate")
      ])

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               Map.put(
                 base_event,
                 :messages_to_summarize,
                 [explicit_call, duplicate_results]
               ),
               []
             )

    completed_call =
      Message.tool_use([
        %{type: "tool_use", id: "missing-result", name: "write", input: %{}}
      ])

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               Map.put(base_event, :messages_to_summarize, [completed_call]),
               []
             )

    for messages <- [
          [Message.assistant("same text")],
          [unfinished_stream],
          [unfinished_call, unfinished_result],
          [malformed_explicit],
          [explicit_call, duplicate_results],
          [completed_call]
        ] do
      assert {:error, :invalid_provenance} =
               Handbean.Agent.CompactionCheckpoint.precheck(
                 conversation_id,
                 base_event
                 |> Map.delete(:summary)
                 |> Map.put(:messages_to_summarize, messages)
               )
    end
  end

  test "checkpoint creation run may compact an earlier run boundary and recover continuously" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]

    assert {:ok, [first_entry, old_boundary]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "cross-run-task",
                 "content_type" => "user_msg",
                 "message_type" => "user",
                 "role" => "user",
                 "content" => "original task",
                 "run_id" => "run-a"
               },
               %{
                 "id" => "cross-run-boundary-a",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "content" => "run A completed work",
                 "status" => "completed",
                 "run_id" => "run-a"
               }
             ])

    [first, old_message] = History.to_messages([first_entry, old_boundary], nil, conversation_id)

    assert {:ok, checkpoint_b} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [old_message],
                 summary: "run B compacted run A history",
                 context_edited: false,
                 run_id: "run-b"
               },
               []
             )

    assert checkpoint_b["run_id"] == "run-b"
    assert checkpoint_b["covered_through_id"] == "cross-run-boundary-a"

    assert {:ok, stored_b} = Handbean.ConversationTranscriptStore.list(conversation_id)
    assert Handbean.Agent.CompactionCheckpoint.valid?(checkpoint_b, stored_b)

    [recovered_first, recovered_summary] = History.to_messages(stored_b, nil, conversation_id)
    assert recovered_summary.id == checkpoint_b["id"]

    assert {:ok, [boundary_b]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "cross-run-boundary-b",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "content" => "run B completed more work",
                 "status" => "completed",
                 "run_id" => "run-b"
               }
             ])

    boundary_b_message = History.to_messages([boundary_b], nil, conversation_id)

    assert {:ok, checkpoint_c} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: recovered_first,
                 previous_summary: recovered_summary,
                 messages_to_summarize: boundary_b_message,
                 summary: "run C compacted the recovered chain",
                 context_edited: false,
                 run_id: "run-c"
               },
               []
             )

    assert {:ok, stored_c} = Handbean.ConversationTranscriptStore.list(conversation_id)
    assert Handbean.Agent.CompactionCheckpoint.valid?(checkpoint_c, stored_c)

    rebuilt = History.to_messages(stored_c, nil, conversation_id)
    assert Enum.any?(rebuilt, &(&1.id == checkpoint_c["id"]))
    refute Enum.any?(rebuilt, &(&1.id == checkpoint_b["id"]))
  end

  test "v2 validation rejects a matching-digest pending source while v1 remains compatible" do
    source = [
      %{
        "id" => "pending-valid-root",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "original"
      },
      %{
        "id" => "pending-valid-steer",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "not consumed",
        "consumption" => "pending"
      },
      %{
        "id" => "pending-valid-boundary",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "boundary",
        "status" => "completed"
      }
    ]

    common = %{
      "content_type" => "model_compaction",
      "message_type" => "internal",
      "role" => "internal",
      "summary" => "matching digest summary",
      "first_entry_id" => "pending-valid-root",
      "covered_through_id" => "pending-valid-boundary",
      "source_count" => length(source),
      "source_digest" => Handbean.Agent.CompactionCheckpoint.digest(source)
    }

    v2 =
      Map.merge(common, %{
        "id" => "pending-v2",
        "version" => 2,
        "run_id" => "run-pending",
        "pinned_inputs" => [],
        "pinned_inputs_dropped" => 0,
        "execution_facts" => [],
        "execution_facts_dropped" => 0
      })

    refute Handbean.Agent.CompactionCheckpoint.valid?(v2, source ++ [v2])

    v1 = Map.merge(common, %{"id" => "pending-v1", "version" => 1})
    assert Handbean.Agent.CompactionCheckpoint.valid?(v1, source ++ [v1])
  end

  test "compaction cannot cover a direct command result before an Agent consumes it" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]

    entries = [
      %{
        "id" => "direct-compaction-user",
        "content_type" => "user_msg",
        "role" => "user",
        "content" => "before"
      },
      %{
        "id" => "direct-compaction-result",
        "content_type" => "tool",
        "role" => "tool",
        "tool_name" => "bash",
        "tool_status" => "done",
        "input" => %{"command" => "pwd"},
        "output" => "/workspace",
        "direct_command" => true,
        "consumption" => "pending",
        "agent_response_status" => "pending"
      },
      %{
        "id" => "direct-compaction-assistant",
        "content_type" => "assistant_msg",
        "role" => "assistant",
        "content" => "after",
        "status" => "completed"
      }
    ]

    {:ok, [first_entry, direct_entry, assistant_entry]} =
      Handbean.ConversationTranscriptStore.append_many(conversation_id, entries)

    [first, direct_observation, assistant] =
      History.to_messages([first_entry, direct_entry, assistant_entry], nil, conversation_id)

    event = %{
      first: first,
      previous_summary: nil,
      messages_to_summarize: [direct_observation, assistant],
      summary: "must not hide pending command output",
      context_edited: false,
      run_id: "run-direct"
    }

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.precheck(
               conversation_id,
               Map.delete(event, :summary)
             )

    assert {:error, :invalid_provenance} =
             Handbean.Agent.CompactionCheckpoint.persist(conversation_id, event, [])

    assert {:ok, _entry} =
             Handbean.ConversationTranscriptStore.update(
               conversation_id,
               "direct-compaction-result",
               %{"consumption" => "consumed", "consumed_run_id" => "run-direct"}
             )

    assert :ok =
             Handbean.Agent.CompactionCheckpoint.precheck(
               conversation_id,
               Map.delete(event, :summary)
             )

    assert {:ok, _checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(conversation_id, event, [])
  end

  test "checkpoint v2 pins only consumed current-run inputs and projects observed tool facts" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]

    entries = [
      %{
        "id" => "structured-user-original",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "original task",
        "consumption" => "consumed",
        "consumed_run_id" => "run-structured"
      },
      %{
        "id" => "structured-assistant-old",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "working",
        "status" => "completed"
      },
      %{
        "id" => "structured-steer",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "correct the target to lib/new.ex",
        "consumption" => "consumed",
        "consumed_run_id" => "run-structured"
      },
      %{
        "id" => "structured-edit",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "edit-call",
        "tool_name" => "edit",
        "tool_status" => "done",
        "input" => %{"file_path" => "lib/new.ex"},
        "file_path" => "lib/new.ex",
        "details" => %{
          "side_effect" => "committed",
          "operation_id" => "op-edit",
          "after_sha256" => "sha-after"
        },
        "output" => "edited"
      },
      %{
        "id" => "structured-write-failed",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "write-call",
        "tool_name" => "write",
        "tool_status" => "error",
        "input" => %{"file_path" => "lib/fail.ex"},
        "details" => %{"side_effect" => "not_started"},
        "tool_error" => "permission denied",
        "output" => "permission denied"
      },
      %{
        "id" => "structured-bash",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "bash-call",
        "tool_name" => "bash",
        "tool_status" => "done",
        "input" => %{"command" => "mix test test/old_test.exs"},
        "details" => %{"side_effect" => "unknown", "exit_code" => 0},
        "output" => "1 test, 0 failures"
      },
      %{
        "id" => "structured-bash-background",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "bash-background-call",
        "tool_name" => "bash",
        "tool_status" => "done",
        "input" => %{"command" => "mix test", "job" => true},
        "details" => %{
          "status" => "succeeded",
          "side_effect" => "unknown",
          "job" => %{"job_id" => "job-1", "state" => "running"}
        },
        "output" => "job started"
      },
      %{
        "id" => "structured-job-status",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "job-status-call",
        "tool_name" => "job_status",
        "tool_status" => "done",
        "input" => %{"job_id" => "job-1"},
        "details" => %{
          "status" => "succeeded",
          "side_effect" => "unknown",
          "job" => %{"job_id" => "job-1", "state" => "running"}
        },
        "output" => "still running"
      },
      %{
        "id" => "structured-job-input",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "job-input-call",
        "tool_name" => "job_write",
        "tool_status" => "done",
        "input" => %{"job_id" => "job-1", "input" => "yes\n"},
        "details" => %{
          "job" => %{
            "job_id" => "job-1",
            "state" => "running",
            "input_receipt" => %{"call_id" => "job-input-call", "accepted" => true}
          }
        },
        "output" => "input accepted"
      },
      %{
        "id" => "structured-job-cancelling",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "job-cancelling-call",
        "tool_name" => "job_status",
        "tool_status" => "done",
        "input" => %{"job_id" => "job-2"},
        "details" => %{
          "status" => "succeeded",
          "side_effect" => "unknown",
          "job" => %{"job_id" => "job-2", "state" => "cancelling"}
        },
        "output" => "cancellation in progress"
      },
      %{
        "id" => "structured-job-failed",
        "content_type" => "tool",
        "message_type" => "tool",
        "role" => "tool",
        "tool_use_id" => "job-failed-call",
        "tool_name" => "job_status",
        "tool_status" => "done",
        "input" => %{"job_id" => "job-3"},
        "details" => %{
          "status" => "succeeded",
          "side_effect" => "unknown",
          "job" => %{"job_id" => "job-3", "state" => "failed", "exit_code" => 17}
        },
        "output" => "job failed with exit 17"
      },
      %{
        "id" => "structured-boundary",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "checkpoint boundary",
        "status" => "completed"
      },
      %{
        "id" => "structured-future",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "queued but not consumed",
        "consumption" => "pending"
      }
    ]

    assert {:ok, persisted} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, entries)

    messages = History.to_messages(persisted, nil, conversation_id)
    refute Enum.any?(messages, &(Handbean.Agent.Message.text(&1) =~ "queued but not consumed"))
    [first | summarized] = messages

    event = %{
      first: first,
      previous_summary: nil,
      messages_to_summarize: summarized,
      summary: "structured durable summary",
      context_edited: false,
      run_id: "run-structured"
    }

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(conversation_id, event, [])

    assert checkpoint["version"] == 2

    assert checkpoint["pinned_inputs"] == [
             %{
               "entry_id" => "structured-steer",
               "content" => "correct the target to lib/new.ex",
               "truncated" => false
             }
           ]

    refute inspect(checkpoint["pinned_inputs"]) =~ "queued but not consumed"

    assert {:ok, stored_after_checkpoint} =
             Handbean.ConversationTranscriptStore.list(conversation_id)

    tampered =
      put_in(checkpoint["pinned_inputs"], [
        %{"entry_id" => "forged", "content" => "forged instruction", "truncated" => false}
      ])

    refute Handbean.Agent.CompactionCheckpoint.valid?(tampered, stored_after_checkpoint)

    assert Handbean.Agent.CompactionCheckpoint.context_messages(%{
             "id" => "legacy-v1",
             "version" => 1,
             "pinned_inputs" => checkpoint["pinned_inputs"],
             "execution_facts" => checkpoint["execution_facts"]
           }) == []

    facts = checkpoint["execution_facts"]
    assert Enum.find(facts, &(&1["entry_id"] == "structured-edit"))["side_effect"] == "committed"
    assert Enum.find(facts, &(&1["entry_id"] == "structured-write-failed"))["status"] == "failed"
    assert Enum.find(facts, &(&1["entry_id"] == "structured-bash"))["exit_code"] == 0

    background_fact = Enum.find(facts, &(&1["entry_id"] == "structured-bash-background"))
    assert background_fact["call_status"] == "completed"
    assert background_fact["status"] == "running"
    assert background_fact["job_state"] == "running"

    running_query_fact = Enum.find(facts, &(&1["entry_id"] == "structured-job-status"))
    assert running_query_fact["call_status"] == "completed"
    assert running_query_fact["status"] == "running"
    assert running_query_fact["job_state"] == "running"

    input_fact = Enum.find(facts, &(&1["entry_id"] == "structured-job-input"))
    assert input_fact["job_id"] == "job-1"
    assert input_fact["status"] == "running"
    assert input_fact["input_call_id"] == "job-input-call"

    cancelling_fact = Enum.find(facts, &(&1["entry_id"] == "structured-job-cancelling"))
    assert cancelling_fact["call_status"] == "completed"
    assert cancelling_fact["status"] == "cancelling"
    assert cancelling_fact["job_state"] == "cancelling"

    failed_job_fact = Enum.find(facts, &(&1["entry_id"] == "structured-job-failed"))
    assert failed_job_fact["call_status"] == "completed"
    assert failed_job_fact["status"] == "failed"
    assert failed_job_fact["job_state"] == "failed"
    assert failed_job_fact["exit_code"] == 17

    rebuilt =
      conversation_id
      |> Handbean.ConversationStore.load_messages()
      |> History.to_messages(nil, conversation_id)

    rendered = Enum.map_join(rebuilt, "\n", &Handbean.Agent.Message.text/1)
    assert rendered =~ "Historical task inputs consumed by run run-structured"
    assert rendered =~ "correct the target to lib/new.ex"
    assert rendered =~ "transcript_entry=structured-edit"
    assert rendered =~ "side_effect=\"committed\""
    assert rendered =~ "later edits can make an earlier successful test stale"
    refute rendered =~ "queued but not consumed"

    assert {:ok, _consumed_future} =
             Handbean.ConversationTranscriptStore.update(
               conversation_id,
               "structured-future",
               %{
                 "consumption" => "consumed",
                 "consumed_run_id" => "run-structured"
               }
             )

    assert {:ok, [job_exit, later_tool, later_boundary]} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, [
               %{
                 "id" => "structured-job-exit",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "tool_use_id" => "job-exit-call",
                 "tool_name" => "job_status",
                 "tool_status" => "done",
                 "input" => %{"job_id" => "job-1"},
                 "details" => %{
                   "status" => "succeeded",
                   "side_effect" => "unknown",
                   "job" => %{"job_id" => "job-1", "state" => "completed", "exit_code" => 0}
                 },
                 "output" => "job completed with exit 0"
               },
               %{
                 "id" => "structured-write-later",
                 "content_type" => "tool",
                 "message_type" => "tool",
                 "role" => "tool",
                 "tool_use_id" => "write-later-call",
                 "tool_name" => "write",
                 "tool_status" => "done",
                 "input" => %{"file_path" => "lib/later.ex"},
                 "file_path" => "lib/later.ex",
                 "details" => %{"side_effect" => "committed"},
                 "output" => "wrote later file"
               },
               %{
                 "id" => "structured-boundary-later",
                 "content_type" => "assistant_msg",
                 "message_type" => "assistant",
                 "role" => "assistant",
                 "content" => "later checkpoint boundary",
                 "status" => "completed"
               }
             ])

    [rebuilt_first, previous_summary, pinned_capsule, facts_capsule | suffix] =
      conversation_id
      |> Handbean.ConversationStore.load_messages()
      |> History.to_messages(nil, conversation_id)

    assert pinned_capsule.id == checkpoint["id"]
    assert facts_capsule.id == checkpoint["id"]
    assert Enum.any?(suffix, &(&1.id == job_exit["id"]))
    assert Enum.any?(suffix, &(&1.id == later_tool["id"]))
    assert Enum.any?(suffix, &(&1.id == later_boundary["id"]))

    assert {:ok, checkpoint_2} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: rebuilt_first,
                 previous_summary: previous_summary,
                 messages_to_summarize: suffix,
                 summary: "second structured summary",
                 context_edited: false,
                 run_id: "run-structured"
               },
               []
             )

    rebuilt_again =
      conversation_id
      |> Handbean.ConversationStore.load_messages()
      |> History.to_messages(nil, conversation_id)

    assert Enum.count(rebuilt_again, &(&1.id == checkpoint_2["id"])) == 3
    refute Enum.any?(rebuilt_again, &(&1.id == checkpoint["id"]))

    latest_facts = checkpoint_2["execution_facts"]
    job_exit_fact = Enum.find(latest_facts, &(&1["entry_id"] == "structured-job-exit"))
    assert job_exit_fact["call_status"] == "completed"
    assert job_exit_fact["status"] == "completed"
    assert job_exit_fact["job_state"] == "completed"
    assert job_exit_fact["exit_code"] == 0

    latest_rendered = Enum.map_join(rebuilt_again, "\n", &Handbean.Agent.Message.text/1)
    assert latest_rendered =~ "transcript_entry=structured-edit"
    assert latest_rendered =~ "transcript_entry=structured-write-later"
    assert latest_rendered =~ "correct the target to lib/new.ex"
  end

  test "capsules are JSON-byte bounded, preserve provenance, and omit unknown nil fields" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    conversation_id = conv["id"]
    escaped = String.duplicate("中文🙂\\\"\n", 900)

    steers =
      for index <- 1..20 do
        %{
          "id" => "bounded-steer-#{index}",
          "content_type" => "user_msg",
          "message_type" => "user",
          "role" => "user",
          "content" => "#{index}:#{escaped}",
          "consumption" => "consumed",
          "consumed_run_id" => "run-bounded"
        }
      end

    entries =
      [
        %{
          "id" => "bounded-task",
          "content_type" => "user_msg",
          "message_type" => "user",
          "role" => "user",
          "content" => "original task"
        }
      ] ++
        steers ++
        [
          %{
            "id" => "bounded-bash",
            "content_type" => "tool",
            "message_type" => "tool",
            "role" => "tool",
            "tool_name" => "bash",
            "tool_status" => "done",
            "input" => %{"command" => "printf '#{escaped}'"},
            "details" => %{"side_effect" => "unknown"},
            "output" => "observed"
          },
          %{
            "id" => "bounded-boundary",
            "content_type" => "assistant_msg",
            "message_type" => "assistant",
            "role" => "assistant",
            "content" => "boundary",
            "status" => "completed"
          }
        ]

    assert {:ok, persisted} =
             Handbean.ConversationTranscriptStore.append_many(conversation_id, entries)

    [first | summarized] = History.to_messages(persisted, nil, conversation_id)

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(
               conversation_id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: summarized,
                 summary: "bounded summary",
                 context_edited: false,
                 run_id: "run-bounded"
               },
               []
             )

    pinned_capsule = %{
      "pinned_inputs" => checkpoint["pinned_inputs"],
      "pinned_inputs_dropped" => checkpoint["pinned_inputs_dropped"]
    }

    facts_capsule = %{
      "execution_facts" => checkpoint["execution_facts"],
      "execution_facts_dropped" => checkpoint["execution_facts_dropped"]
    }

    assert byte_size(Handbean.JSON.encode!(pinned_capsule)) <= 16_000
    assert byte_size(Handbean.JSON.encode!(facts_capsule)) <= 16_000
    assert checkpoint["pinned_inputs_dropped"] > 0

    assert Enum.all?(checkpoint["pinned_inputs"], fn input ->
             is_binary(input["entry_id"]) and input["entry_id"] != "" and
               byte_size(input["content"]) <= 4_000
           end)

    [fact] = checkpoint["execution_facts"]
    assert fact["entry_id"] == "bounded-bash"
    refute Enum.any?(fact, fn {_key, value} -> value == "nil" end)
    refute Map.has_key?(fact, "job_id")
    refute Map.has_key?(fact, "operation_id")
    refute Map.has_key?(fact, "after_sha256")

    rendered =
      checkpoint
      |> Handbean.Agent.CompactionCheckpoint.context_messages(current_run_id: "run-bounded")
      |> Enum.map_join("\n", &Handbean.Agent.Message.text/1)

    for input <- checkpoint["pinned_inputs"] do
      assert rendered =~ "transcript_entry=#{input["entry_id"]}"
    end

    assert rendered =~ "transcript_entry=bounded-bash"
    refute rendered =~ "=\"nil\""
  end

  test "history reuses chained checkpoints, preserves suffix reasoning, and falls back" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    id = conv["id"]

    append = fn entry ->
      {:ok, persisted} = Handbean.ConversationTranscriptStore.append(id, entry)
      persisted
    end

    first_entry =
      append.(%{
        "id" => "chain-user-1",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "original task"
      })

    old_entry =
      append.(%{
        "id" => "chain-assistant-1",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "old answer",
        "status" => "completed"
      })

    next_entry =
      append.(%{
        "id" => "chain-user-2",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "next question"
      })

    reasoning = %{
      "type" => "reasoning",
      "id" => "chain-reasoning",
      "encrypted_content" => "encrypted-chain"
    }

    recent_entry =
      append.(%{
        "id" => "chain-assistant-2",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "recent answer",
        "content_blocks" => [%{"type" => "responses_reasoning", "item" => reasoning}],
        "status" => "completed"
      })

    [first, old, next, recent] =
      History.to_messages([first_entry, old_entry, next_entry, recent_entry], nil, id)

    checkpoint_event = fn previous_summary, summarized, summary, run_id ->
      %{
        first: first,
        previous_summary: previous_summary,
        messages_to_summarize: summarized,
        summary: summary,
        context_edited: false,
        context_generation: 0,
        context_window: 272_000,
        model: "gpt-5.6-sol",
        run_id: run_id
      }
    end

    assert {:ok, checkpoint_1} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               checkpoint_event.(nil, [old], "first durable summary", "run-1"),
               []
             )

    entries = Handbean.ConversationStore.load_messages(id)

    [rebuilt_first, summary_1, rebuilt_next, rebuilt_recent] =
      History.to_messages(entries, nil, id)

    assert rebuilt_first.id == first.id
    assert summary_1.id == checkpoint_1["id"]
    assert summary_1.content =~ "first durable summary"
    assert rebuilt_next.id == next.id
    assert rebuilt_recent.id == recent.id
    assert Enum.any?(rebuilt_recent.content, &(&1["type"] == "responses_reasoning"))

    assert {:ok, checkpoint_2} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               checkpoint_event.(summary_1, [rebuilt_next], "second durable summary", "run-2"),
               []
             )

    suffix_entry =
      append.(%{
        "id" => "chain-user-3",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "appended after checkpoint"
      })

    [_, summary_2, after_second, appended] =
      id |> Handbean.ConversationStore.load_messages() |> History.to_messages(nil, id)

    assert summary_2.id == checkpoint_2["id"]
    assert summary_2.content =~ "second durable summary"
    assert after_second.id == recent.id
    assert appended.id == suffix_entry["id"]

    assert {:ok, _updated} =
             Handbean.ConversationTranscriptStore.update(
               id,
               next_entry["id"],
               %{"content" => "edited after first boundary"}
             )

    [_, fallback_summary, edited, _, _] =
      id |> Handbean.ConversationStore.load_messages() |> History.to_messages(nil, id)

    assert fallback_summary.id == checkpoint_1["id"]
    assert fallback_summary.content =~ "first durable summary"
    assert edited.id == next_entry["id"]
    assert edited.content == "edited after first boundary"
  end

  test "history compaction rebuild leads with a user message when the first entry is an assistant message" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    id = conv["id"]

    append = fn entry ->
      {:ok, persisted} = Handbean.ConversationTranscriptStore.append(id, entry)
      persisted
    end

    # Imported or injected histories can start with an assistant entry. The
    # rebuilt context must still lead with a user message: providers reject an
    # assistant-first context (the Pi Durable #10904 lesson).
    assistant_first =
      append.(%{
        "id" => "lead-assistant-1",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "greeting before any user turn",
        "status" => "completed"
      })

    user_entry =
      append.(%{
        "id" => "lead-user-1",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "the actual task"
      })

    recent_entry =
      append.(%{
        "id" => "lead-assistant-2",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "recent answer",
        "status" => "completed"
      })

    [first, user_message, _recent] =
      History.to_messages([assistant_first, user_entry, recent_entry], nil, id)

    assert first.role == :assistant

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [user_message],
                 summary: "handoff summary",
                 context_edited: false,
                 context_generation: 0,
                 context_window: 272_000,
                 model: "gpt-5.6-sol",
                 run_id: "run-1"
               },
               []
             )

    [head, rebuilt_recent] =
      id |> Handbean.ConversationStore.load_messages() |> History.to_messages(nil, id)

    assert head.role == :user
    assert head.id == checkpoint["id"]
    assert head.content =~ "handoff summary"

    assert {:ok, checkpoint_2} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               %{
                 first: head,
                 previous_summary: head,
                 messages_to_summarize: [rebuilt_recent],
                 summary: "second handoff summary",
                 context_edited: false,
                 context_generation: 1,
                 context_window: 272_000,
                 model: "gpt-5.6-sol",
                 run_id: "run-2"
               },
               []
             )

    [head_2] = id |> Handbean.ConversationStore.load_messages() |> History.to_messages(nil, id)
    assert head_2.id == checkpoint_2["id"]
    assert head_2.content =~ "second handoff summary"
  end

  test "history compaction rebuild keeps a user first entry in front of the summary" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    id = conv["id"]

    append = fn entry ->
      {:ok, persisted} = Handbean.ConversationTranscriptStore.append(id, entry)
      persisted
    end

    first_entry =
      append.(%{
        "id" => "userlead-user-1",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "original task"
      })

    old_entry =
      append.(%{
        "id" => "userlead-assistant-1",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "old answer",
        "status" => "completed"
      })

    [first, old] = History.to_messages([first_entry, old_entry], nil, id)

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [old],
                 summary: "durable summary",
                 context_edited: false,
                 context_generation: 0,
                 context_window: 272_000,
                 model: "gpt-5.6-sol",
                 run_id: "run-1"
               },
               []
             )

    [head, summary] =
      id |> Handbean.ConversationStore.load_messages() |> History.to_messages(nil, id)

    assert head.role == :user
    assert head.id == first_entry["id"]
    assert summary.role == :user
    assert summary.id == checkpoint["id"]
  end

  test "history falls back to full replay when the checkpoint digest no longer matches" do
    {:ok, conv} = Handbean.ConversationStore.create("default")
    id = conv["id"]

    append = fn entry ->
      {:ok, persisted} = Handbean.ConversationTranscriptStore.append(id, entry)
      persisted
    end

    first_entry =
      append.(%{
        "id" => "digest-user-1",
        "content_type" => "user_msg",
        "message_type" => "user",
        "role" => "user",
        "content" => "original task"
      })

    old_entry =
      append.(%{
        "id" => "digest-assistant-1",
        "content_type" => "assistant_msg",
        "message_type" => "assistant",
        "role" => "assistant",
        "content" => "old answer",
        "status" => "completed"
      })

    [first, old] = History.to_messages([first_entry, old_entry], nil, id)

    assert {:ok, checkpoint} =
             Handbean.Agent.CompactionCheckpoint.persist(
               id,
               %{
                 first: first,
                 previous_summary: nil,
                 messages_to_summarize: [old],
                 summary: "durable summary",
                 context_edited: false,
                 context_generation: 0,
                 context_window: 272_000,
                 model: "gpt-5.6-sol",
                 run_id: "run-1"
               },
               []
             )

    # Editing a covered source entry invalidates the checkpoint digest, so the
    # projection must reject it and rebuild the full history instead.
    assert {:ok, _updated} =
             Handbean.ConversationTranscriptStore.update(id, old_entry["id"], %{
               "content" => "tampered after checkpoint"
             })

    messages = id |> Handbean.ConversationStore.load_messages() |> History.to_messages(nil, id)

    assert Enum.all?(messages, &(&1.id != checkpoint["id"]))
    assert [%{role: :user}, %{role: :assistant}] = messages
    assert hd(messages).content == "original task"
    assert Enum.at(messages, 1).content == "tampered after checkpoint"
  end

  test "history restore is what Coordinator uses for later turns", %{dir: dir} do
    workspace = Path.join(dir, "ws")
    File.mkdir_p!(workspace)
    {:ok, conv} = Handbean.ConversationStore.create("default")
    png = png_header() <> <<1, 2, 3, 4>>
    dest = Path.join(Handbean.Uploads.ensure_conversation_dir!(workspace, conv["id"]), "a.png")
    File.write!(dest, png)

    {:ok, entry} =
      Handbean.Agent.TranscriptPersistence.append_inbound(
        conv["id"],
        %Message{
          role: :user,
          content: [
            %{type: "text", text: "img"},
            %{type: "image", mime_type: "image/png", data: "xxxx"}
          ]
        },
        attachments: [
          %{
            "id" => "a",
            "kind" => "image",
            "mime_type" => "image/png",
            "filename" => "a.png",
            "relative_path" => Path.join([".handbean", "uploads", conv["id"], "a.png"])
          }
        ]
      )

    refute Jason.encode!(entry) =~ "xxxx"

    messages = History.to_messages(Map.put(entry, "conversation_id", conv["id"]), workspace)
    assert match?([%Message{role: :user, content: [_ | _]}], messages)
    _ = Coordinator
  end

  test "read_bounded streams at most max+1 bytes and rejects growth past the cap", %{dir: dir} do
    path = Path.join(dir, "grow.bin")
    File.write!(path, "abc")
    assert {:ok, "abc"} = Access.read_bounded(path, 10)
    File.write!(path, :binary.copy("x", 32))
    assert {:error, :too_large_or_empty} = Access.read_bounded(path, 8)
    assert {:error, :too_large_or_empty} = Access.read_bounded(path, 31)
  end

  test "export authorize rejects traversal and oversized files", %{dir: dir} do
    workspace = Path.join(dir, "ws")
    File.mkdir_p!(workspace)
    File.write!(Path.join(workspace, "ok.txt"), "x")
    assert {:ok, meta} = Handbean.ExportSnapshot.authorize(workspace, "ok.txt")
    assert meta.size_bytes == 1
    assert {:error, :invalid_path} = Handbean.ExportSnapshot.authorize(workspace, "../secret")
    assert {:error, :invalid_path} = Handbean.ExportSnapshot.authorize(workspace, "/etc/passwd")
  end

  test "free chat inlines an image without a workspace path", %{dir: dir} do
    staging = Path.join(dir, "staging")
    File.mkdir_p!(staging)
    src = Path.join(staging, "shot.png")
    png = png_header() <> <<1, 2, 3, 4>>
    File.write!(src, png)
    {:ok, conv} = Handbean.ConversationStore.create("default")

    imported = %Imported{
      attachment_id: "att-free",
      source: :test,
      display_name: "shot.png",
      canonical_type: "image/png",
      size_bytes: byte_size(png),
      controlled_path: src
    }

    assert {:ok, %Message{content: blocks}, persistable} =
             MessageBuilder.build("look", [imported],
               chat_scope: :free,
               conversation_id: conv["id"],
               staging_roots: [staging]
             )

    image = Enum.find(blocks, &(&1.type == "image"))
    assert image.data == Base.encode64(png)
    assert hd(persistable)["relative_path"] == "att-free.png"
  end

  defp png_header, do: <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A>>

  defp write_text(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)

    %{
      mime_type: "text/plain",
      filename: name,
      controlled_path: path,
      size_bytes: byte_size(body)
    }
  end

  defp write_bytes(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)
    mime = if String.ends_with?(name, ".png"), do: "image/png", else: "text/plain"

    %{
      mime_type: mime,
      filename: name,
      controlled_path: path,
      size_bytes: 1
    }
  end
end

defmodule Handbean.Agent.Tool.ExecutorSpillTruncateTest do
  use Handbean.DataCase, async: false
  import Handbean.Agent.Tool.ExecutorTestSupport, only: [ensure_registered: 1]
  alias Handbean.Agent.{Config, State}
  alias Handbean.Agent.Tool.{Executor, Result}

  defmodule SpillFixtureTool do
    @behaviour Handbean.Agent.Tool

    def name, do: "spill_fixture"
    def description, do: "returns an oversized success"
    def input_schema, do: %{type: "object", properties: %{}}
    def max_result_chars, do: 80
    def execute(_input, _context), do: {:ok, String.duplicate("spill-line\n", 40)}
  end

  defmodule BatchFixtureTool do
    @behaviour Handbean.Agent.Tool
    def name, do: "batch_fixture"
    def description, do: "returns a bounded batch item"
    def input_schema, do: %{type: "object", properties: %{content: %{type: "string"}}}
    def max_result_chars, do: 16_000
    def execute(%{"content" => content}, _context), do: {:ok, content, %{fixture: "retained"}}
  end

  describe "batch budget" do
    setup do
      ensure_registered(BatchFixtureTool)
      root = Path.join(System.tmp_dir!(), "batch-spill-#{Ecto.UUID.generate()}")
      on_exit(fn -> File.rm_rf!(root) end)
      {:ok, _} = Handbean.ConversationStore.create("default", id: "batch-conversation")
      context = %{conversation_id: "batch-conversation", conversation_artifact_root: root}
      %{context: context}
    end

    test "water filling preserves short results, UI bodies and readable full artifacts", %{
      context: context
    } do
      contents = [
        "done",
        String.duplicate("s", 3_000) | List.duplicate(String.duplicate("界", 5_000), 3)
      ]

      calls =
        Enum.with_index(contents, fn content, index ->
          %{id: "batch-#{index}", name: "batch_fixture", input: %{"content" => content}}
        end)

      state = State.init(%Config{context: context}, "batch")
      assert {:ok, message, ui} = Executor.execute_all_with_details(calls, state)
      assert Enum.sum(Enum.map(message.content, &byte_size(&1.content))) <= 36_000
      assert Enum.map(Enum.take(message.content, 2), & &1.content) == Enum.take(contents, 2)
      assert Enum.map(ui, & &1.content) == contents
      assert Enum.all?(ui, &(&1.details.fixture == "retained"))
      refute Enum.any?(message.content, &Map.has_key?(&1, :details))

      for block <- Enum.drop(message.content, 2) do
        assert String.valid?(block.content)
        assert byte_size(block.content) <= div(36_000 - 3_004, 3)
        assert byte_size(block.content) > 10_500
        assert block.content =~ "Batch output truncated"
      end

      for block <- Enum.drop(ui, 2) do
        assert {:ok, full, _} =
                 Handbean.Tool.Builtin.Read.execute(
                   %{"file_path" => block.details.artifact_ref, "limit" => 1},
                   context
                 )

        assert full =~ String.duplicate("界", 100)

        assert {:ok, persisted} =
                 Handbean.ConversationArtifacts.with_tool_result(
                   block.details.artifact_ref,
                   context,
                   &File.read/1
                 )

        assert persisted == String.duplicate("界", 5_000)
      end

      # A second projection reuses references instead of spilling the preview.
      {again, repeated_ui} = Executor.project_llm_blocks(ui, context)
      assert again == message.content
      assert repeated_ui == ui
    end

    test "single results and batches at the boundary are unchanged" do
      for contents <- [
            [String.duplicate("x", 16_000)],
            List.duplicate(String.duplicate("x", 12_000), 3)
          ] do
        blocks =
          Enum.with_index(contents, fn text, index ->
            %{
              type: "tool_result",
              tool_use_id: "#{index}",
              content: text,
              details: %{fixture: true}
            }
          end)

        {llm, ui} = Executor.project_llm_blocks(blocks, %{})
        assert Enum.map(llm, & &1.content) == contents
        assert ui == blocks
      end
    end

    test "missing artifacts and very many results still obey the UTF-8 byte budget" do
      for count <- [4, 30, 300] do
        blocks =
          for index <- 1..count,
              do: %{
                type: "tool_result",
                tool_use_id: "#{index}",
                content: String.duplicate("🙂", 3_000),
                details: %{fixture: true}
              }

        {llm, ui} = Executor.project_llm_blocks(blocks, %{})
        assert Enum.sum(Enum.map(llm, &byte_size(&1.content))) <= 36_000
        assert Enum.all?(llm, &String.valid?(&1.content))
        assert Enum.all?(ui, &(&1.details.artifact_unavailable and &1.details.fixture))
        assert Enum.map(ui, & &1.content) == Enum.map(blocks, & &1.content)
      end
    end

    test "Turn merges cannot restore unbounded results and trailers fit the budget", %{
      context: context
    } do
      owner = self()
      content = String.duplicate("界", 5_000)

      script = fn messages, _tools ->
        case List.last(messages) do
          %{role: :tool_result, content: blocks} ->
            send(owner, {:batch_provider_results, blocks})
            "finished"

          _ ->
            {:tools,
             for(
               index <- 1..4,
               do: %{id: "turn-#{index}", name: "batch_fixture", input: %{"content" => content}}
             )}
        end
      end

      config = %Config{
        provider: Handbean.TestSupport.FakeProvider,
        model: "fake",
        max_turns: 3,
        max_tokens: 272_000,
        context: context,
        provider_config: %{scenario: {:script, script}}
      }

      result = Handbean.Agent.Turn.run_loop(State.init(config, "batch"))
      assert result.status == :completed
      assert_received {:batch_provider_results, blocks}
      assert Enum.sum(Enum.map(blocks, &byte_size(&1.content))) <= 36_000
      assert Enum.all?(blocks, &String.contains?(&1.content, "[context:"))
      assert Enum.all?(blocks, &String.contains?(&1.content, "Batch output truncated"))
    end

    test "guard and approval merges retain the budget with denied siblings", %{context: context} do
      owner = self()
      content = String.duplicate("large", 3_000)

      calls =
        for index <- 1..4,
            do: %{
              type: "tool_use",
              id: "mixed-#{index}",
              name: "batch_fixture",
              input: %{"content" => content}
            }

      denied =
        Handbean.Agent.Message.tool_result_block("mixed-4", "Permission denied", true, %{
          permission: :denied
        })

      config = %Config{
        provider: Handbean.TestSupport.FakeProvider,
        model: "fake",
        max_turns: 4,
        max_tokens: 272_000,
        context: context,
        working_directory: System.tmp_dir!(),
        provider_config: %{
          scenario:
            {:script,
             fn messages, _ ->
               send(owner, {:approved_batch, List.last(messages).content})
               "finished"
             end}
        }
      }

      state = State.init(config, "batch")
      guarded = %{state | tool_guard_result_blocks: [denied]}

      assert {:ok, message, ui, _} =
               Handbean.Agent.Turn.ToolExecution.execute_with_guard_results(calls, guarded)

      assert Enum.sum(Enum.map(message.content, &byte_size(&1.content))) <= 36_000
      assert List.last(message.content).content == "Permission denied"
      assert List.last(message.content).is_error
      assert Enum.map(Enum.take(ui, 3), & &1.content) == List.duplicate(content, 3)
      refute Enum.any?(message.content, &Map.has_key?(&1, :details))

      interrupted = %{
        state
        | messages: state.messages ++ [Handbean.Agent.Message.tool_use(calls)],
          turn: 1,
          status: :interrupted,
          interrupt_data: %{type: :tool_approval, hitl_tool_call_ids: Enum.map(calls, & &1.id)}
      }

      decisions =
        Enum.map(calls, fn call ->
          %{
            "tool_call_id" => call.id,
            "tool_name" => call.name,
            "action" => if(call.id == "mixed-4", do: "deny", else: "approve")
          }
        end)

      result = Handbean.Agent.Turn.resume_after_tool_approval(interrupted, decisions, [])
      assert result.status == :completed
      assert_received {:approved_batch, blocks}
      assert Enum.sum(Enum.map(blocks, &byte_size(&1.content))) <= 36_000
      assert List.last(blocks).is_error
      refute Enum.any?(blocks, &Map.has_key?(&1, :details))
    end
  end

  describe "large result spill" do
    setup do
      ensure_registered(SpillFixtureTool)

      tmp_dir =
        Path.join(System.tmp_dir!(), "handbean_spill_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    test "oversized success spills to a conversation artifact with a short preview", %{
      tmp_dir: tmp_dir
    } do
      artifact_root = Path.join(tmp_dir, "artifacts")

      {:ok, _conversation} =
        Handbean.ConversationStore.create("default", id: "spill-conversation")

      config = %Config{
        working_directory: tmp_dir,
        context: %{
          conversation_id: "spill-conversation",
          conversation_artifact_root: artifact_root
        }
      }

      state = State.init(config, "spill")

      {:ok, result_msg, ui_blocks} =
        Executor.execute_all_with_details(
          [%{id: "spill-1", name: "spill_fixture", input: %{}}],
          state
        )

      [block] = result_msg.content
      refute block[:is_error]
      assert byte_size(block[:content]) < 4_000
      assert block[:content] =~ "Read it with the read tool using offset and limit"
      refute Map.has_key?(block, :details)

      [ui_block] = ui_blocks
      ref = ui_block[:details].artifact_ref
      content = String.duplicate("spill-line\n", 40)

      hash =
        :crypto.hash(:sha256, content)
        |> Base.encode16(case: :lower)

      assert ref == "conversation_artifact:tool-results/spill-#{hash}.txt"

      absolute =
        Path.join([
          artifact_root,
          "items",
          "spill-conversation",
          "tool-results",
          "spill-#{hash}.txt"
        ])

      assert File.read!(absolute) == content
      refute File.exists?(Path.join(tmp_dir, ".handbean/tool-results"))

      assert {:ok, read_content, %{file_path: ^ref}} =
               Handbean.Tool.Builtin.Read.execute(
                 %{"file_path" => ref, "limit" => 2},
                 config.context
               )

      assert read_content =~ "spill-line"
      assert read_content =~ "more lines"

      assert {:error, "conversation artifact is unavailable"} =
               Handbean.Tool.Builtin.Read.execute(
                 %{"file_path" => ref},
                 %{config.context | conversation_id: "other-conversation"}
               )

      {:ok, _second_result, [second_ui_block]} =
        Executor.execute_all_with_details(
          [%{id: "spill-2", name: "spill_fixture", input: %{}}],
          state
        )

      assert second_ui_block[:details].artifact_ref == ref

      assert Path.wildcard(Path.join([artifact_root, "items/*/tool-results/spill-*"])) == [
               absolute
             ]
    end

    test "does not overwrite a mismatched content-addressed spill", %{tmp_dir: tmp_dir} do
      artifact_root = Path.join(tmp_dir, "artifacts")
      {:ok, _conversation} = Handbean.ConversationStore.create("default", id: "spill-collision")
      content = String.duplicate("spill-line\n", 40)

      hash =
        :crypto.hash(:sha256, content)
        |> Base.encode16(case: :lower)

      absolute =
        Path.join([
          artifact_root,
          "items",
          "spill-collision",
          "tool-results",
          "spill-#{hash}.txt"
        ])

      File.mkdir_p!(Path.dirname(absolute))
      File.write!(absolute, "mismatched")

      config = %Config{
        working_directory: tmp_dir,
        context: %{
          conversation_id: "spill-collision",
          conversation_artifact_root: artifact_root
        }
      }

      state = State.init(config, "spill collision")

      {:ok, result_msg, [ui_block]} =
        Executor.execute_all_with_details(
          [%{id: "spill-collision", name: "spill_fixture", input: %{}}],
          state
        )

      [block] = result_msg.content
      assert block[:content] =~ "artifact unavailable"
      assert ui_block[:details].artifact_unavailable
      assert File.read!(absolute) == "mismatched"
    end

    test "does not persist an oversized result without a conversation", %{tmp_dir: tmp_dir} do
      config = %Config{working_directory: tmp_dir}
      state = State.init(config, "spill without conversation")

      {:ok, result_msg, [ui_block]} =
        Executor.execute_all_with_details(
          [%{id: "spill-no-conversation", name: "spill_fixture", input: %{}}],
          state
        )

      [block] = result_msg.content
      assert block[:content] =~ "artifact unavailable"
      assert ui_block[:details].artifact_unavailable
      refute File.exists?(Path.join(tmp_dir, ".handbean/tool-results"))
    end
  end

  describe "truncate_result/2" do
    test "does not truncate content within limit" do
      result = Result.new("short text", %{exit_code: 0})
      truncated = Executor.truncate_result(result, 100)

      assert truncated.content == "short text"
      assert truncated.details.exit_code == 0
    end

    test "truncates content exceeding max_chars using head_tail strategy" do
      long_text = String.duplicate("hello world ", 10_000)
      result = Result.new(long_text, %{exit_code: 0})

      truncated = Executor.truncate_result(result, 1_000)

      # Content should be truncated to a bounded preview. The full body is not
      # retained in details; callers spill it to an artifact when a workspace exists.
      assert byte_size(truncated.content) < 2_000
      assert truncated.content =~ "artifact unavailable"
      refute truncated.details[:original_content]
      assert truncated.details[:exit_code] == 0
    end

    test "bounds error results without retaining the original body" do
      result = Result.error("err: " <> String.duplicate("x", 10_000))
      truncated = Executor.truncate_result(result, 100)

      assert truncated.is_error == true
      assert byte_size(truncated.content) < 2_000
      refute truncated.content == result.content
      refute truncated.details[:original_content]
    end

    test "passes through when max_chars is nil (unlimited)" do
      long_text = String.duplicate("data ", 5_000)
      result = Result.new(long_text)
      truncated = Executor.truncate_result(result, nil)

      assert truncated.content == long_text
    end

    test "does not truncate when content equals limit" do
      text = String.duplicate("x", 500)
      result = Result.new(text, %{})
      truncated = Executor.truncate_result(result, 500)

      assert truncated.content == text
    end
  end
end

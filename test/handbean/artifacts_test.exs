defmodule Handbean.ArtifactsTest do
  use Handbean.DataCase, async: false

  alias Handbean.{Artifacts, ConversationStore, Repo}
  alias Handbean.Storage.Conversation
  alias Handbean.Tool.Builtin.{EditArtifact, ListArtifacts, ReadArtifact, WriteArtifact}

  setup do
    id = "artifacts-#{System.unique_integer([:positive])}"
    assert {:ok, _} = ConversationStore.create_free(id: id)
    %{id: id, context: %{conversation_id: id, chat_scope: :free}}
  end

  test "create, summary, exact replace and stale writes", %{id: id} do
    Phoenix.PubSub.subscribe(Handbean.PubSub, "conversation:updated")
    assert {:ok, doc} = Artifacts.write(id, "plan", %{title: "计划", content: "aaa"}, nil, "agent")
    assert doc.revision == 1

    assert_receive {:artifact_updated,
                    %{conversation_id: ^id, artifact_id: artifact_id, revision: 1}}

    assert artifact_id == doc.id
    assert {:ok, [summary]} = Artifacts.list(id)
    refute Map.has_key?(summary, :content)

    assert {:error, {:revision_conflict, 1}} =
             Artifacts.write(id, "plan", %{content: "other"}, nil, "agent")

    assert {:error, :old_string_ambiguous} = Artifacts.edit(id, doc.id, "aa", "z", 1, "agent")
    assert {:error, :invalid_input} = Artifacts.edit(id, doc.id, "", "z", 1, "agent")
    assert {:ok, changed} = Artifacts.write(id, doc.id, %{title: "User"}, 1, "user")
    assert changed.revision == 2
    assert {:error, {:revision_conflict, 2}} = Artifacts.edit(id, doc.id, "aaa", "z", 1, "agent")
    assert {:ok, changed} = Artifacts.edit(id, doc.id, "aaa", "z", 2, "agent")
    assert changed.content == "z"
  end

  test "byte limits and per-conversation quota", %{id: id} do
    assert {:error, :content_too_large} =
             Artifacts.write(
               id,
               "too-large",
               %{title: "x", content: String.duplicate("中", 87_382)},
               nil,
               "user"
             )

    for i <- 1..20 do
      assert {:ok, _} = Artifacts.write(id, "doc-#{i}", %{title: "x", content: ""}, nil, "user")
    end

    assert {:error, :artifact_limit} =
             Artifacts.write(id, "extra", %{title: "x", content: ""}, nil, "user")
  end

  test "concurrent edits choose one revision winner", %{id: id} do
    assert {:ok, doc} = Artifacts.write(id, "race", %{title: "x", content: "one"}, nil, "user")
    parent = self()

    tasks =
      for text <- ["two", "three"] do
        Task.async(fn ->
          send(parent, {:ready, self()})
          receive do: (:go -> :ok)
          Artifacts.write(id, doc.id, %{content: text}, 1, "user")
        end)
      end

    pids =
      for _ <- tasks do
        assert_receive {:ready, pid}
        pid
      end

    Enum.each(pids, &send(&1, :go))
    results = Enum.map(tasks, &Task.await/1)
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, {:revision_conflict, 2}}, &1)) == 1
  end

  test "pending deletion rejects changes and parent deletion cascades", %{id: id} do
    assert {:ok, doc} = Artifacts.write(id, "plan", %{title: "x", content: "x"}, nil, "user")
    Repo.update_all(from(c in Conversation, where: c.id == ^id), set: [status: "pending_delete"])

    assert {:error, :conversation_pending_delete} =
             Artifacts.write(id, doc.id, %{content: "y"}, 1, "user")

    assert {:error, :conversation_pending_delete} = Artifacts.list(id)
    assert {:error, :conversation_pending_delete} = Artifacts.read(id, doc.id)
    Repo.delete_all(from(c in Conversation, where: c.id == ^id))
    assert Repo.get(Handbean.Storage.Artifact, doc.id) == nil
  end

  test "deletion and writes serialize without an orphan", %{id: id} do
    assert {:ok, doc} =
             Artifacts.write(id, "race-delete", %{title: "x", content: "x"}, nil, "user")

    parent = self()

    writer =
      Task.async(fn ->
        send(parent, {:delete_race_ready, self()})
        receive do: (:go -> :ok)
        Artifacts.write(id, doc.id, %{content: "new"}, 1, "user")
      end)

    deleter =
      Task.async(fn ->
        send(parent, {:delete_race_ready, self()})
        receive do: (:go -> :ok)

        Handbean.Storage.WriteTransaction.run(fn ->
          Repo.update_all(from(c in Conversation, where: c.id == ^id),
            set: [status: "pending_delete"]
          )
        end)
      end)

    for _ <- 1..2 do
      assert_receive {:delete_race_ready, pid}
      send(pid, :go)
    end

    assert {:ok, {1, _}} = Task.await(deleter)

    assert Task.await(writer)
           |> then(&(match?({:ok, _}, &1) or match?({:error, :conversation_pending_delete}, &1)))

    assert {:error, :conversation_pending_delete} =
             Artifacts.write(id, doc.id, %{content: "late"}, 1, "user")

    Repo.delete_all(from(c in Conversation, where: c.id == ^id))
    assert Repo.get(Handbean.Storage.Artifact, doc.id) == nil
  end

  test "checklist shares positions and ignores code", %{id: id} do
    content =
      "- [ ] first\r\n  - [x] nested\r\n> - [ ] quote\r\n\r\n```\r\n- [ ] code\r\n```\r\n\r\n    - [ ] indent\r\n"

    assert {:ok, items} = Artifacts.task_items(content)
    assert Enum.map(items, &{&1.line, &1.checked}) == [{1, false}, {2, true}, {3, false}]

    assert {:ok, doc} =
             Artifacts.write(id, "tasks", %{title: "Tasks", content: content}, nil, "user")

    assert {:ok, changed} = Artifacts.set_task_checked(id, doc.id, 1, false, 1, "user")
    assert changed.content == String.replace(content, "- [x] nested", "- [ ] nested")
    assert {:ok, same} = Artifacts.set_task_checked(id, doc.id, 1, false, 2, "user")
    assert same.revision == 2

    assert {:error, {:revision_conflict, 2}} =
             Artifacts.set_task_checked(id, doc.id, 0, true, 1, "user")
  end

  test "empty tasks toggle without changing line endings", %{id: id} do
    for {number, ending} <- Enum.with_index(["\n", "\r\n", "\r", ""]) do
      content = "- [ ]" <> number

      assert {:ok, doc} =
               Artifacts.write(
                 id,
                 "empty-#{ending}",
                 %{title: "Empty", content: content},
                 nil,
                 "user"
               )

      assert {:ok, changed} = Artifacts.set_task_checked(id, doc.id, 0, true, 1, "user")
      assert changed.content == "- [x]" <> number
    end
  end

  test "duplicate checklist labels retain source positions and invalid input fails closed", %{
    id: id
  } do
    content = "- [ ] same\n- [ ] same\n"
    assert {:ok, [%{line: 1, index: 0}, %{line: 2, index: 1}]} = Artifacts.task_items(content)

    assert {:ok, doc} =
             Artifacts.write(id, "duplicate", %{title: "D", content: content}, nil, "user")

    assert {:ok, updated} = Artifacts.set_task_checked(id, doc.id, 1, true, 1, "user")
    assert updated.content == "- [ ] same\n- [x] same\n"
    assert {:error, :invalid_content} = Artifacts.task_items(<<255>>)
  end

  test "free-chat tools bind pagination to revision and deny writes in read-only mode", %{
    id: id,
    context: context
  } do
    policy = Handbean.Permissions.ToolPolicy.from_workspace(nil)

    for name <- ~w(list_artifacts read_artifact write_artifact edit_artifact) do
      assert :auto == Handbean.Permissions.ToolPolicy.decision(policy, %{name: name, input: %{}})
      assert name in Enum.map(Handbean.Agent.free_chat_tools(), & &1.name())
    end

    assert {:ok, output} =
             WriteArtifact.execute(
               %{
                 "artifact" => "report",
                 "title" => "Report",
                 "content" => String.duplicate("a", 16_001)
               },
               context
             )

    assert {:ok, %{"id" => doc_id, "revision" => 1}} = Handbean.JSON.decode(output)
    assert {:ok, _} = ListArtifacts.execute(%{}, context)
    assert {:ok, page} = ReadArtifact.execute(%{"artifact" => doc_id}, context)

    assert {:ok, %{"truncated" => true, "next_offset" => next_offset}} =
             Handbean.JSON.decode(page)

    assert is_integer(next_offset) and next_offset > 0

    assert {:error, "expected_revision_required"} =
             ReadArtifact.execute(%{"artifact" => doc_id, "offset" => next_offset}, context)

    assert {:ok, _} = Artifacts.write(id, doc_id, %{content: "new"}, 1, "user")

    assert {:error, "revision_conflict" <> _} =
             ReadArtifact.execute(
               %{"artifact" => doc_id, "offset" => next_offset, "expected_revision" => 1},
               context
             )

    assert {:error, "read_only"} =
             EditArtifact.execute(
               %{
                 "artifact" => doc_id,
                 "old_string" => "new",
                 "new_string" => "bad",
                 "expected_revision" => 2
               },
               Map.put(context, :delegated_read_only, true)
             )

    assert {:error, "not_accessible"} =
             ListArtifacts.execute(%{}, Map.delete(context, :chat_scope))
  end

  test "tool results survive the result contract and continue by Unicode codepoint", %{
    id: id,
    context: context
  } do
    title = String.duplicate("\"\\中", 60)
    content = String.duplicate("中\"\\\n\u0001é🙂", 5_000)
    slug = String.duplicate("z", 80)

    assert {:ok, artifact} =
             Artifacts.write(id, slug, %{title: title, content: content}, nil, "user")

    assert read_pages(artifact.id, context, 0, [], 1) == content

    assert {:error, "invalid_offset"} =
             ReadArtifact.execute(
               %{
                 "artifact" => artifact.id,
                 "offset" => length(String.codepoints(content)),
                 "expected_revision" => 1
               },
               context
             )
  end

  test "list pages fit the result contract even with twenty escaped titles", %{
    id: id,
    context: context
  } do
    for index <- 1..20 do
      title = String.duplicate("\u0001", 200)
      slug = "#{index}-" <> String.duplicate("z", 76)
      assert {:ok, _} = Artifacts.write(id, slug, %{title: title, content: ""}, nil, "user")
    end

    assert {:ok, first_page} = ListArtifacts.execute(%{}, context)
    assert {:ok, %{"truncated" => true}} = Handbean.JSON.decode(first_page)
    summaries = list_pages(context, 0, [])
    assert length(summaries) == 20
    assert length(Enum.uniq_by(summaries, & &1["id"])) == 20
  end

  test "real deletion request closes artifact reads and writes", %{id: id} do
    assert {:ok, artifact} =
             Artifacts.write(id, "deletion", %{title: "T", content: "body"}, nil, "user")

    assert {:ok, [^id]} = Handbean.ConversationStore.Deletion.request(id)
    assert {:error, :conversation_pending_delete} = Artifacts.read(id, artifact.id)
    assert {:error, :conversation_pending_delete} = Artifacts.list(id)

    assert {:error, :conversation_pending_delete} =
             Artifacts.write(id, artifact.id, %{content: "stale"}, 1, "agent")
  end

  test "concurrent creates enforce slug uniqueness and the final quota slot", %{id: id} do
    results = concurrent_creates(id, ["same", "same"])
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, {:revision_conflict, 1}}, &1)) == 1

    for number <- 1..18 do
      assert {:ok, _} =
               Artifacts.write(id, "existing-#{number}", %{title: "x", content: ""}, nil, "user")
    end

    results = concurrent_creates(id, ["last-one", "last-two"])
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, :artifact_limit}, &1)) == 1
    assert {:ok, artifacts} = Artifacts.list(id)
    assert length(artifacts) == 20
  end

  test "acceptance_contract resolves canonical goal slugs and checklist fallback", %{id: id} do
    assert {:ok, nil} = Artifacts.acceptance_contract(id)

    assert {:ok, _} =
             Artifacts.write(
               id,
               "notes",
               %{title: "Notes", content: "Plain prose without tasks"},
               nil,
               "agent"
             )

    assert {:ok, nil} = Artifacts.acceptance_contract(id)

    assert {:ok, custom} =
             Artifacts.write(
               id,
               "release-checklist",
               %{title: "Release", content: "- [ ] run mix test\n- [x] update docs\n"},
               nil,
               "agent"
             )

    assert {:ok,
            %{
              artifact_id: custom_id,
              slug: "release-checklist",
              title: "Release",
              revision: 1,
              last_edited_by: "agent",
              criteria: [
                %{id: "C1", index: 0, line: 1, text: "run mix test", checked: false},
                %{id: "C2", index: 1, line: 2, text: "update docs", checked: true}
              ]
            }} = Artifacts.acceptance_contract(id)

    assert custom_id == custom.id

    assert {:ok, goal} =
             Artifacts.write(
               id,
               "goal",
               %{
                 title: "Session Goal",
                 content:
                   "Keep single runtime state machine.\n\n- [ ] wire artifacts to advisor\n"
               },
               nil,
               "user"
             )

    assert {:ok,
            %{
              artifact_id: goal_id,
              slug: "goal",
              title: "Session Goal",
              revision: 1,
              last_edited_by: "user",
              criteria: [
                %{id: "C1", index: 0, line: 3, text: "wire artifacts to advisor", checked: false}
              ]
            }} = Artifacts.acceptance_contract(id)

    assert goal_id == goal.id
  end

  test "16-byte slugs are accepted while 36-byte UUID slugs remain rejected", %{id: id} do
    slug_16 = "sixteen-char-key"
    assert byte_size(slug_16) == 16

    assert {:ok, doc} =
             Artifacts.write(
               id,
               slug_16,
               %{title: "Sixteen", content: "16-byte slug works"},
               nil,
               "user"
             )

    assert doc.slug == slug_16
    assert {:ok, by_slug} = Artifacts.read(id, slug_16)
    assert by_slug.id == doc.id
    assert {:ok, by_id} = Artifacts.read(id, doc.id)
    assert by_id.slug == slug_16

    assert {:error, :invalid_input} =
             Artifacts.write(
               id,
               Ecto.UUID.generate(),
               %{title: "UUID", content: "disallowed"},
               nil,
               "user"
             )
  end

  defp concurrent_creates(id, slugs) do
    parent = self()

    tasks =
      Enum.map(slugs, fn slug ->
        Task.async(fn ->
          send(parent, {:creator_ready, self()})
          receive do: (:go -> :ok)
          Artifacts.write(id, slug, %{title: "x", content: ""}, nil, "user")
        end)
      end)

    pids =
      for _ <- tasks do
        assert_receive {:creator_ready, pid}
        pid
      end

    Enum.each(pids, &send(&1, :go))
    Enum.map(tasks, &Task.await/1)
  end

  defp read_pages(id, context, offset, acc, revision) do
    input = %{"artifact" => id, "offset" => offset, "expected_revision" => revision}
    assert {:ok, output} = ReadArtifact.execute(input, context)

    projected =
      Handbean.Agent.Tool.ResultContract.project(Handbean.Agent.Tool.Result.from_text(output))

    assert projected.content == output

    assert {:ok, %{"content" => text, "next_offset" => next, "truncated" => truncated}} =
             Handbean.JSON.decode(projected.content)

    if truncated do
      assert next == offset + length(String.codepoints(text))
      read_pages(id, context, next, [text | acc], revision)
    else
      assert is_nil(next)
      [text | acc] |> Enum.reverse() |> Enum.join()
    end
  end

  defp list_pages(context, offset, acc) do
    assert {:ok, output} = ListArtifacts.execute(%{"offset" => offset}, context)

    projected =
      Handbean.Agent.Tool.ResultContract.project(Handbean.Agent.Tool.Result.from_text(output))

    assert projected.content == output

    assert {:ok, %{"artifacts" => items, "next_offset" => next, "truncated" => truncated}} =
             Handbean.JSON.decode(projected.content)

    if truncated, do: list_pages(context, next, acc ++ items), else: acc ++ items
  end
end

defmodule HandbeanProbe.HomeScreenArtifactsTest do
  use HandbeanProbe.HomeScreenCase

  alias Handbean.{Artifacts, ConversationStore}

  test "project and free conversations isolate drafts and ignore stale document actions", %{
    view: view
  } do
    {:ok, project} = ConversationStore.create("default", title: "Project")
    {:ok, free} = ConversationStore.create_free(title: "Free")
    project_id = project["id"]
    free_id = free["id"]

    {:ok, one} =
      Artifacts.write(
        project_id,
        "notes",
        %{title: "Project notes", content: "one"},
        nil,
        "agent"
      )

    {:ok, two} =
      Artifacts.write(free_id, "notes", %{title: "Free notes", content: "two"}, nil, "agent")

    view = open(view, project_id, one.id)

    view =
      info(view, {:change, {:artifact_field, project_id, one.id, :content, 1}, "project draft"})

    view = info(view, {:tap, {:conversation, free_id}})
    assert assigns(view).artifact_selected == nil
    assert assigns(view).artifact_list == []
    view = open(view, free_id, two.id)
    view = info(view, {:change, {:artifact_field, free_id, two.id, :content, 1}, "free draft"})
    view = info(view, {:tap, {:artifact_save, project_id, one.id, 1}})

    view =
      info(
        view,
        {:artifact_updated, %{conversation_id: project_id, artifact_id: one.id, revision: 1}}
      )

    assert assigns(view).artifact_selected == {free_id, two.id}
    assert assigns(view).artifact_drafts[{free_id, two.id}].content == "free draft"
    assert {:ok, %{content: "one"}} = Artifacts.read(project_id, one.id)

    view = open(view, project_id, one.id)
    assert assigns(view).artifact_drafts[{project_id, one.id}].content == "project draft"
    view = info(view, {:tap, {:artifact_save, project_id, one.id, 1}})

    assert {:ok, %{content: "project draft", last_edited_by: "user", revision: 2}} =
             Artifacts.read(project_id, one.id)

    assert assigns(view).artifact_drafts[{free_id, two.id}].content == "free draft"
  end

  test "remote update and save conflict preserve a draft until the user rebases", %{view: view} do
    {:ok, conversation} = ConversationStore.create_free(title: "Conflict")
    id = conversation["id"]
    {:ok, artifact} = Artifacts.write(id, "plan", %{title: "Plan", content: "base"}, nil, "agent")
    view = open(view, id, artifact.id)
    view = info(view, {:change, {:artifact_field, id, artifact.id, :content, 1}, "my draft"})

    {:ok, remote} =
      Artifacts.write(id, artifact.id, %{content: "remote"}, artifact.revision, "agent")

    view =
      info(
        view,
        {:artifact_updated,
         %{conversation_id: id, artifact_id: artifact.id, revision: remote.revision}}
      )

    draft = assigns(view).artifact_drafts[{id, artifact.id}]
    assert draft.base.content == "base"
    assert draft.remote.content == "remote"
    assert draft.content == "my draft"
    view = info(view, {:tap, {:artifact_save, id, artifact.id, 1}})
    assert {:ok, %{content: "remote"}} = Artifacts.read(id, artifact.id)
    assert assigns(view).artifact_drafts[{id, artifact.id}].content == "my draft"
    view = info(view, {:tap, {:artifact_rebase, id, artifact.id, remote.revision}})
    assert assigns(view).artifact_drafts[{id, artifact.id}].base.revision == remote.revision
    view = info(view, {:tap, {:artifact_save, id, artifact.id, remote.revision}})
    assert {:ok, %{content: "my draft", revision: 3}} = Artifacts.read(id, artifact.id)
    assert assigns(view).artifact_drafts[{id, artifact.id}].remote.revision == 3
  end

  test "checklist writes use the shared index and never overwrite a dirty draft", %{view: view} do
    {:ok, conversation} = ConversationStore.create_free(title: "Tasks")
    id = conversation["id"]
    content = "- [ ] first\n\n```\n- [ ] example\n```\n\n- [ ] second"

    {:ok, artifact} =
      Artifacts.write(id, "tasks", %{title: "Tasks", content: content}, nil, "agent")

    view = open(view, id, artifact.id)
    assert text(view) =~ "first"
    assert text(view) =~ "second"
    view = info(view, {:tap, {:artifact_task, id, artifact.id, 1, true, 1}})
    assert {:ok, updated} = Artifacts.read(id, artifact.id)
    assert updated.content =~ "- [x] second"
    assert updated.content =~ "- [ ] example"
    view = info(view, {:change, {:artifact_field, id, artifact.id, :content, 2}, "unsaved"})
    _view = info(view, {:tap, {:artifact_task, id, artifact.id, 0, true, 2}})
    assert {:ok, %{revision: 2, content: saved}} = Artifacts.read(id, artifact.id)
    assert saved =~ "- [ ] first"
  end

  test "a delayed checklist action never changes a different task after a refresh", %{view: view} do
    {:ok, conversation} = ConversationStore.create_free(title: "Task race")
    id = conversation["id"]

    {:ok, artifact} =
      Artifacts.write(id, "tasks", %{title: "Tasks", content: "- [ ] A"}, nil, "agent")

    view = open(view, id, artifact.id)

    stale_action =
      view
      |> tree()
      |> flatten()
      |> Enum.find_value(fn node ->
        case node.props[:on_tap] do
          {_, {:artifact_task, ^id, artifact_id, 0, true, 1} = action}
          when artifact_id == artifact.id ->
            action

          _ ->
            nil
        end
      end)

    assert stale_action
    {:ok, remote} = Artifacts.write(id, artifact.id, %{content: "- [ ] B\n- [ ] A"}, 1, "agent")

    view =
      info(
        view,
        {:artifact_updated,
         %{conversation_id: id, artifact_id: artifact.id, revision: remote.revision}}
      )

    assert assigns(view).artifact_drafts[{id, artifact.id}].base.revision == 2
    view = info(view, {:tap, stale_action})
    assert {:ok, %{content: "- [ ] B\n- [ ] A", revision: 2}} = Artifacts.read(id, artifact.id)
    _view = info(view, {:tap, {:artifact_task, id, artifact.id, 1, true, 2}})
    assert {:ok, %{content: "- [ ] B\n- [x] A", revision: 3}} = Artifacts.read(id, artifact.id)
  end

  test "delayed edits and saves require review after the displayed version changes", %{view: view} do
    {:ok, conversation} = ConversationStore.create_free(title: "Delayed edits")
    id = conversation["id"]

    {:ok, artifact} =
      Artifacts.write(id, "notes", %{title: "Notes", content: "old"}, nil, "agent")

    view = open(view, id, artifact.id)
    {:ok, remote} = Artifacts.write(id, artifact.id, %{content: "new server"}, 1, "agent")

    view =
      info(
        view,
        {:artifact_updated,
         %{conversation_id: id, artifact_id: artifact.id, revision: remote.revision}}
      )

    view = info(view, {:change, {:artifact_field, id, artifact.id, :content, 1}, "l"})
    [%{id: previous_id}] = assigns(view).artifact_drafts[{id, artifact.id}].late_inputs
    view = info(view, {:change, {:artifact_field, id, artifact.id, :content, 1}, "late"})
    view = info(view, {:change, {:artifact_field, id, artifact.id, :content, 1}, "late local"})
    draft = assigns(view).artifact_drafts[{id, artifact.id}]
    assert draft.content == "new server"
    assert [%{id: candidate_id, value: "late local", revision: 1}] = draft.late_inputs
    assert candidate_id != previous_id
    view = info(view, {:tap, {:artifact_late_input, id, artifact.id, previous_id, :apply}})
    view = info(view, {:tap, {:artifact_late_input, id, artifact.id, previous_id, :discard}})

    assert [%{id: ^candidate_id, value: "late local"}] =
             assigns(view).artifact_drafts[{id, artifact.id}].late_inputs

    view = info(view, {:tap, {:artifact_save, id, artifact.id, 1}})
    view = info(view, {:tap, {:artifact_save, id, artifact.id, 2}})
    assert {:ok, %{content: "new server", revision: 2}} = Artifacts.read(id, artifact.id)
    view = info(view, {:tap, {:artifact_late_input, id, artifact.id, candidate_id, :apply}})
    assert assigns(view).artifact_drafts[{id, artifact.id}].content == "late local"
    _view = info(view, {:tap, {:artifact_save, id, artifact.id, 2}})
    assert {:ok, %{content: "late local", revision: 3}} = Artifacts.read(id, artifact.id)
  end

  test "switching documents and typing after save retain independent unsaved content", %{
    view: view
  } do
    {:ok, conversation} = ConversationStore.create_free(title: "Drafts")
    id = conversation["id"]
    {:ok, first} = Artifacts.write(id, "first", %{title: "First", content: "one"}, nil, "user")
    {:ok, second} = Artifacts.write(id, "second", %{title: "Second", content: "two"}, nil, "user")
    view = open(view, id, first.id)
    view = info(view, {:change, {:artifact_field, id, first.id, :content, 1}, "first draft"})
    view = info(view, {:tap, :artifact_list})
    view = info(view, {:tap, {:artifact_open, id, second.id}})
    view = info(view, {:change, {:artifact_field, id, second.id, :content, 1}, "sent"})
    view = info(view, {:tap, {:artifact_save, id, second.id, 1}})

    view =
      info(view, {:change, {:artifact_field, id, second.id, :content, 2}, "typed after save"})

    view = info(view, {:tap, :artifact_list})
    view = info(view, {:tap, {:artifact_open, id, first.id}})
    assert assigns(view).artifact_drafts[{id, first.id}].content == "first draft"
    view = info(view, {:tap, {:artifact_open, id, second.id}})
    assert assigns(view).artifact_drafts[{id, second.id}].content == "typed after save"
    assert {:ok, %{content: "sent"}} = Artifacts.read(id, second.id)
  end

  test "blank free chat creates a document without sending or losing the composer", %{view: view} do
    assert_blank_document(view, :new_free_chat, :free)
  end

  test "blank project chat creates a document without sending or losing the composer", %{
    view: view
  } do
    assert_blank_document(view, :new_chat, :workspace)
  end

  test "old blank-page document taps cannot materialize a different workspace or generation", %{
    view: view,
    dir: dir
  } do
    view = info(view, {:tap, :new_chat})
    stale = HandbeanProbe.HomeScreen.Artifacts.entry_action(assigns(view))
    view = info(view, {:tap, :new_chat})
    view = info(view, {:tap, stale})
    assert assigns(view).chat == nil
    path = Path.join(dir, "other-workspace")
    File.mkdir_p!(path)
    {:ok, workspace} = Handbean.WorkspaceStore.add(path, name: "Other")
    view = info(view, {:tap, {:workspace, workspace["id"]}})
    view = info(view, {:tap, :new_chat})
    view = info(view, {:tap, stale})
    assert assigns(view).chat == nil
    assert assigns(view).workspace["id"] == workspace["id"]
  end

  test "document creation failure leaves the new conversation and composer intact", %{view: view} do
    view = info(view, {:tap, :new_free_chat})
    view = info(view, {:change, :draft, "keep me"})
    view = open_documents(view)
    id = assigns(view).chat.conversation["id"]

    for n <- 1..20 do
      assert {:ok, _} =
               Artifacts.write(
                 id,
                 "doc-#{n}",
                 %{title: "Document #{n}", content: ""},
                 nil,
                 "user"
               )
    end

    view = info(view, {:tap, {:artifact_new, id}})
    assert assigns(view).chat.conversation["id"] == id
    assert assigns(view).draft == "keep me"
    assert assigns(view).artifact_selected == nil

    assert text(view) =~
             gettext("Could not create the document. Your message draft is preserved.")

    assert {:error, :not_found} = Handbean.Agent.Runner.status(id)
  end

  test "oversized delayed text remains recoverable and is clearly marked", %{view: view} do
    {:ok, conversation} = ConversationStore.create_free(title: "Oversize")
    id = conversation["id"]

    {:ok, artifact} =
      Artifacts.write(id, "notes", %{title: "Notes", content: "old"}, nil, "agent")

    view = open(view, id, artifact.id)
    {:ok, remote} = Artifacts.write(id, artifact.id, %{content: "server"}, 1, "agent")

    view =
      info(
        view,
        {:artifact_updated,
         %{conversation_id: id, artifact_id: artifact.id, revision: remote.revision}}
      )

    oversized = String.duplicate("你", 90_000)
    view = info(view, {:change, {:artifact_field, id, artifact.id, :content, 1}, oversized})

    view =
      info(
        view,
        {:change, {:artifact_field, id, artifact.id, :title, 1}, String.duplicate("x", 201)}
      )

    candidates = assigns(view).artifact_drafts[{id, artifact.id}].late_inputs
    assert length(candidates) == 2
    assert Enum.any?(candidates, &(&1.field == :content and &1.value == oversized))

    assert text(view) =~
             gettext("This text exceeds the document limit. Shorten it before saving.")
  end

  test "document actions require a visible current conversation", %{view: view} do
    {:ok, visible} = ConversationStore.create_free(title: "Visible")
    {:ok, other} = ConversationStore.create_free(title: "Other")

    {:ok, doc} =
      Artifacts.write(other["id"], "other", %{title: "Other", content: "secret"}, nil, "agent")

    view = info(view, {:tap, {:conversation, visible["id"]}})
    view = open_documents(view)
    view = info(view, {:tap, {:artifact_open, other["id"], doc.id}})
    view = info(view, {:tap, {:artifact_new, other["id"]}})
    assert {:ok, []} = Artifacts.list(visible["id"])
    assert assigns(view).artifact_selected == nil
    assert assigns(view).artifact_drafts == %{}
  end

  test "merging only accepts the displayed server revision and keeps the comparison visible", %{
    view: view
  } do
    {:ok, conversation} = ConversationStore.create_free(title: "Merge")
    id = conversation["id"]

    {:ok, artifact} =
      Artifacts.write(
        id,
        "merge",
        %{title: "Merge", content: "local old\nremote old"},
        nil,
        "agent"
      )

    view = open(view, id, artifact.id)

    view =
      info(
        view,
        {:change, {:artifact_field, id, artifact.id, :content, 1}, "local new\nremote old"}
      )

    {:ok, second} =
      Artifacts.write(id, artifact.id, %{content: "local old\nremote v2"}, 1, "agent")

    view =
      info(
        view,
        {:artifact_updated,
         %{conversation_id: id, artifact_id: artifact.id, revision: second.revision}}
      )

    {:ok, third} =
      Artifacts.write(id, artifact.id, %{content: "local old\nremote v3"}, 2, "agent")

    view = info(view, {:tap, {:artifact_rebase, id, artifact.id, 2}})
    draft = assigns(view).artifact_drafts[{id, artifact.id}]
    assert draft.base.revision == 1
    assert draft.remote.revision == 3
    assert draft.content == "local new\nremote old"
    view = info(view, {:tap, {:artifact_save, id, artifact.id, 1}})
    assert {:ok, %{content: "local old\nremote v3"}} = Artifacts.read(id, artifact.id)
    view = info(view, {:tap, {:artifact_rebase, id, artifact.id, third.revision}})
    assert text(view) =~ "local old"
    assert text(view) =~ "remote v3"

    view =
      info(
        view,
        {:change, {:artifact_field, id, artifact.id, :content, 3}, "local new\nremote v3"}
      )

    view = info(view, {:tap, {:artifact_save, id, artifact.id, 3}})

    assert {:ok, %{content: "local new\nremote v3", revision: 4}} =
             Artifacts.read(id, artifact.id)

    refute assigns(view).artifact_drafts[{id, artifact.id}].reviewing
  end

  test "pending deletion clears only the affected conversation projection and drafts", %{
    view: view
  } do
    {:ok, first} = ConversationStore.create_free(title: "First")
    {:ok, second} = ConversationStore.create_free(title: "Second")
    {:ok, a} = Artifacts.write(first["id"], "a", %{title: "A", content: "a"}, nil, "user")
    {:ok, b} = Artifacts.write(second["id"], "b", %{title: "B", content: "b"}, nil, "user")
    view = open(view, first["id"], a.id)
    view = info(view, {:change, {:artifact_field, first["id"], a.id, :content, 1}, "first draft"})
    view = open(view, second["id"], b.id)

    view =
      info(view, {:change, {:artifact_field, second["id"], b.id, :content, 1}, "second draft"})

    view = info(view, {:conversations_pending_delete, [first["id"]]})
    assert assigns(view).artifact_selected == {second["id"], b.id}
    assert assigns(view).artifact_drafts[{second["id"], b.id}].content == "second draft"
    refute Map.has_key?(assigns(view).artifact_drafts, {first["id"], a.id})
    view = info(view, {:conversations_pending_delete, [second["id"]]})
    assert assigns(view).artifact_selected == nil
    assert assigns(view).artifact_list == []
    refute Map.has_key?(assigns(view).artifact_drafts, {first["id"], a.id})
    refute Map.has_key?(assigns(view).artifact_drafts, {second["id"], b.id})
  end

  test "a failed save preserves the draft and iOS can render it", %{view: view} do
    HandbeanProbe.NativePlatform.put!(:ios)
    {:ok, conversation} = ConversationStore.create_free(title: "Failure")
    id = conversation["id"]

    {:ok, artifact} =
      Artifacts.write(id, "plan", %{title: "Plan", content: "saved"}, nil, "agent")

    view = open(view, id, artifact.id)
    view = info(view, {:change, {:artifact_field, id, artifact.id, :title, 1}, ""})
    view = info(view, {:change, {:artifact_field, id, artifact.id, :content, 1}, "unsaved"})
    view = info(view, {:tap, {:artifact_save, id, artifact.id, 1}})
    assert assigns(view).artifact_drafts[{id, artifact.id}].content == "unsaved"
    assert {:ok, %{content: "saved", revision: 1}} = Artifacts.read(id, artifact.id)

    assert text(view) =~
             gettext(
               "Title must be nonempty, at most 200 characters and at most 1024 UTF-8 bytes. Your draft is preserved."
             )

    long_bytes = String.duplicate("👨‍👩‍👧‍👦", 50)
    assert String.length(long_bytes) < 200 and byte_size(long_bytes) > 1024
    view = info(view, {:change, {:artifact_field, id, artifact.id, :title, 1}, long_bytes})
    view = info(view, {:tap, {:artifact_save, id, artifact.id, 1}})

    assert text(view) =~
             gettext(
               "Title must be nonempty, at most 200 characters and at most 1024 UTF-8 bytes. Your draft is preserved."
             )

    assert assigns(view).artifact_drafts[{id, artifact.id}].title == long_bytes
    assert {:ok, %{revision: 1}} = Artifacts.read(id, artifact.id)
  end

  test "delayed artifact_field change events preserve drafts after leaving the editor or page", %{
    view: view
  } do
    {:ok, conversation} = ConversationStore.create("default", title: "Late input")
    id = conversation["id"]

    {:ok, first} =
      Artifacts.write(id, "first", %{title: "First", content: "initial-1"}, nil, "user")

    {:ok, second} =
      Artifacts.write(id, "second", %{title: "Second", content: "initial-2"}, nil, "user")

    view = open(view, id, first.id)

    # Leave the detail editor back to the artifact list before the native change arrives
    view = info(view, {:tap, :artifact_list})
    assert assigns(view).artifact_selected == nil

    view =
      info(view, {:change, {:artifact_field, id, first.id, :content, 1}, "edited-before-back"})

    assert assigns(view).artifact_drafts[{id, first.id}].content == "edited-before-back"

    # Leave the artifacts page back to chat and verify another delayed change still updates the existing draft
    view = info(view, {:tap, {:conversation, id}})
    assert assigns(view).page == :chat

    view =
      info(view, {:change, {:artifact_field, id, first.id, :title, 1}, "First updated"})

    assert assigns(view).artifact_drafts[{id, first.id}].title == "First updated"

    # Unopened documents still do not get stray drafts created
    view =
      info(view, {:change, {:artifact_field, id, second.id, :content, 1}, "stray-unopened"})

    refute Map.has_key?(assigns(view).artifact_drafts, {id, second.id})
  end

  defp assert_blank_document(view, new_action, scope) do
    {:ok, old} = ConversationStore.create("default", title: "Existing conversation")

    {:ok, old_doc} =
      Artifacts.write(old["id"], "old", %{title: "Old", content: "unchanged"}, nil, "user")

    view = info(view, {:tap, {:conversation, old["id"]}})
    view = info(view, {:tap, new_action})
    view = info(view, {:change, :draft, "keep this composer text"})
    assert assigns(view).chat == nil
    view = open_documents(view)
    new_conversation = assigns(view).chat.conversation
    id = new_conversation["id"]
    assert id != old["id"]
    assert ConversationStore.free?(new_conversation) == (scope == :free)
    assert assigns(view).draft == "keep this composer text"
    view = info(view, {:tap, {:artifact_new, id}})
    assert {^id, artifact_id} = assigns(view).artifact_selected
    assert {:ok, %{content: "", last_edited_by: "user"}} = Artifacts.read(id, artifact_id)
    assert {:ok, %{content: "unchanged", revision: 1}} = Artifacts.read(old["id"], old_doc.id)
    assert assigns(view).draft == "keep this composer text"
    assert {:error, :not_found} = Handbean.Agent.Runner.status(id)
    assert {:ok, []} = Handbean.ConversationTranscriptStore.list(id)
  end

  defp open_documents(view) do
    action = HandbeanProbe.HomeScreen.Artifacts.entry_action(assigns(view))
    info(view, {:tap, action})
  end

  defp open(view, conversation_id, artifact_id) do
    view
    |> info({:tap, {:conversation, conversation_id}})
    |> open_documents()
    |> info({:tap, {:artifact_open, conversation_id, artifact_id}})
  end
end

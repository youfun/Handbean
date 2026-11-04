defmodule HandbeanWeb.WorkspaceLive.ArtifactsTest do
  use HandbeanWeb.WorkspaceLiveCase

  alias Handbean.Artifacts
  alias Handbean.ConversationStore

  test "a reloaded free conversation opens its saved document from a tool card and list", %{
    conn: conn
  } do
    {:ok, free} = ConversationStore.create_free(title: "Reload")
    id = free["id"]

    {:ok, first} =
      Artifacts.write(id, "notes", %{title: "自由对话验收", content: "# Notes\n- [ ] 待办"}, nil, "user")

    {:ok, document} =
      Artifacts.write(
        id,
        first.id,
        %{content: "# Notes\n- [ ] 待办\n\nAgent 已更新"},
        first.revision,
        "agent"
      )

    output =
      Handbean.JSON.encode!(%{
        id: document.id,
        conversation_id: id,
        title: document.title,
        revision: document.revision,
        open: "artifact:#{document.id}"
      })

    {:ok, _} =
      Handbean.ConversationTranscriptStore.append(id, %{
        "id" => "tool-artifact-reload",
        "role" => "tool",
        "content_type" => "tool",
        "tool_name" => "edit_artifact",
        "tool_status" => "done",
        "output" => output
      })

    {:ok, view, _} = live(conn, "/c/#{id}")
    assert has_element?(view, "button[phx-click='artifact_open']", "Open Artifact")
    view |> element("button[phx-click='artifact_open']", "Open Artifact") |> render_click()
    assert render(view) =~ "Agent 已更新"
    assert render(view) =~ "Revision 2"
    render_click(view, "toggle_right_panel")
    render_click(view, "toggle_right_panel")
    view |> element(".artifact-list button", "自由对话验收") |> render_click()
    assert render(view) =~ "Agent 已更新"
  end

  test "project and free conversations create, edit, and reopen their own documents", %{
    conn: conn
  } do
    {:ok, project} = ConversationStore.create("default", title: "Project")
    {:ok, free} = ConversationStore.create_free(title: "Free")

    for {path, conversation} <- [
          {"/w/default/c/#{project["id"]}", project},
          {"/c/#{free["id"]}", free}
        ] do
      {:ok, view, _} = live(conn, path)
      render_click(view, "select_right_panel_view", %{"view" => "artifacts"})
      render_click(view, "artifact_create")
      {:ok, [artifact]} = Artifacts.list(conversation["id"])

      view
      |> form("#artifact-editor", %{"title" => "Shared notes", "content" => "# Hello\n- [ ] task"})
      |> render_submit()

      assert {:ok, saved} = Artifacts.read(conversation["id"], artifact.id)
      assert saved.title == "Shared notes"
      assert saved.content == "# Hello\n- [ ] task"
      assert saved.revision == 2

      render_click(view, "artifact_mode", %{"mode" => "rendered"})
      assert render(view) =~ "# Hello"
      render_click(view, "artifact_open", %{"id" => artifact.id})
      assert render(view) =~ "Shared notes"
    end
  end

  test "a remote change preserves the draft until the user merges both versions", %{conn: conn} do
    {:ok, conversation} = ConversationStore.create("default", title: "Merge")
    id = conversation["id"]
    {:ok, doc} = Artifacts.write(id, "notes", %{title: "Notes", content: "one\ntwo"}, nil, "user")
    {:ok, view, _} = live(conn, "/w/default/c/#{id}")
    render_click(view, "artifact_open", %{"id" => doc.id})
    render_click(view, "artifact_mode", %{"mode" => "edit"})

    view
    |> form("#artifact-editor", %{"title" => "Notes", "content" => "local one\ntwo"})
    |> render_change()

    {:ok, remote} = Artifacts.write(id, doc.id, %{content: "one\nremote two"}, 1, "agent")
    assert render(view) =~ "remote two"
    assert render(view) =~ "local one"

    view
    |> form("#artifact-editor", %{"title" => "Notes", "content" => "local one\nremote two"})
    |> render_change()

    render_click(view, "artifact_confirm_merge", %{
      "id" => doc.id,
      "revision" => Integer.to_string(remote.revision)
    })

    view
    |> form("#artifact-editor", %{"title" => "Notes", "content" => "local one\nremote two"})
    |> render_submit()

    assert {:ok, saved} = Artifacts.read(id, doc.id)
    assert saved.content == "local one\nremote two"
    assert saved.revision == 3
  end

  test "creating a document in a new free draft creates a separate conversation without starting an agent",
       %{conn: conn} do
    {:ok, original} = ConversationStore.create_free(title: "Original")
    original_id = original["id"]

    {:ok, original_doc} =
      Artifacts.write(
        original_id,
        "original",
        %{title: "Original document", content: "original content"},
        nil,
        "user"
      )

    {:ok, view, _} = live(conn, "/c/#{original_id}")
    render_click(view, "artifact_open", %{"id" => original_doc.id})
    assert render(view) =~ "original content"

    render_click(view, "new_free_conversation")
    refute render(view) =~ "original content"

    render_click(view, "artifact_save", %{
      "artifact_id" => original_doc.id,
      "title" => "Overwritten",
      "content" => "bad",
      "expected_revision" => "1"
    })

    view
    |> form("#new-conversation-composer", %{"message" => "Please review my document"})
    |> render_change()

    render_click(view, "artifact_create")
    new_id = :sys.get_state(view.pid).socket.assigns.current_conversation_id
    refute new_id == original_id
    assert {:ok, [new_doc]} = Artifacts.list(new_id)
    assert {:ok, unchanged} = Artifacts.read(original_id, original_doc.id)
    assert unchanged.content == "original content"
    assert unchanged.revision == 1
    assert new_doc.title == "Untitled document"
    assert render(view) =~ "Please review my document"
    refute :sys.get_state(view.pid).socket.assigns.running
    assert ConversationStore.transcript_empty?(new_id)

    render_click(view, "select_free_conversation", %{"id" => original_id})
    assert render(view) =~ "original content"
    render_click(view, "new_free_conversation")
    refute render(view) =~ "original content"
    render_click(view, "close_new_conversation")
    assert render(view) =~ "original content"
  end

  test "switching documents preserves each draft and blocks foreign ids", %{conn: conn} do
    {:ok, conversation} = ConversationStore.create_free(title: "Drafts")
    {:ok, other} = ConversationStore.create_free(title: "Other")
    id = conversation["id"]

    {:ok, first} =
      Artifacts.write(id, "first", %{title: "First", content: "first base"}, nil, "user")

    {:ok, second} =
      Artifacts.write(id, "second", %{title: "Second", content: "second base"}, nil, "user")

    {:ok, foreign} =
      Artifacts.write(
        other["id"],
        "foreign",
        %{title: "Secret", content: "foreign content"},
        nil,
        "user"
      )

    {:ok, view, _} = live(conn, "/c/#{id}")
    render_click(view, "artifact_open", %{"id" => first.id})
    render_click(view, "artifact_mode", %{"mode" => "edit"})

    view
    |> form("#artifact-editor", %{"title" => "First", "content" => "my first draft"})
    |> render_change()

    render_click(view, "artifact_open", %{"id" => second.id})
    render_click(view, "artifact_mode", %{"mode" => "edit"})

    view
    |> form("#artifact-editor", %{"title" => "Second", "content" => "my second draft"})
    |> render_change()

    render_click(view, "artifact_open", %{"id" => first.id})
    assert render(view) =~ "my first draft"
    render_click(view, "artifact_open", %{"id" => foreign.id})
    refute render(view) =~ "foreign content"
    render_click(view, "artifact_open", %{"id" => second.id})
    assert render(view) =~ "my second draft"
  end

  test "new documents may open an idle panel but later updates do not take focus from a draft", %{
    conn: conn
  } do
    {:ok, free} = ConversationStore.create_free(title: "Focus")
    id = free["id"]
    {:ok, view, _} = live(conn, "/c/#{id}")
    {:ok, first} = Artifacts.write(id, "one", %{title: "First", content: "first"}, nil, "agent")
    assert render(view) =~ "first"
    render_click(view, "artifact_mode", %{"mode" => "edit"})

    view
    |> form("#artifact-editor", %{"title" => "First", "content" => "my draft"})
    |> render_change()

    {:ok, second} =
      Artifacts.write(id, "two", %{title: "Second", content: "second"}, nil, "agent")

    assert render(view) =~ "my draft"
    {:ok, _} = Artifacts.write(id, second.id, %{content: "second changed"}, 1, "agent")
    assert render(view) =~ "my draft"
    assert render(view) =~ "Second updated to revision 2"
    assert render(view) =~ first.title
    render_click(view, "artifact_open", %{"id" => second.id})
    assert render(view) =~ "second changed"
  end

  test "an edit delayed until after a remote patch keeps its original revision", %{conn: conn} do
    {:ok, free} = ConversationStore.create_free(title: "Race")
    id = free["id"]
    {:ok, doc} = Artifacts.write(id, "notes", %{title: "Notes", content: "base"}, nil, "user")
    {:ok, view, _} = live(conn, "/c/#{id}")
    render_click(view, "artifact_open", %{"id" => doc.id})
    render_click(view, "artifact_mode", %{"mode" => "edit"})
    {:ok, remote} = Artifacts.write(id, doc.id, %{content: "remote update"}, 1, "agent")
    assert render(view) =~ "remote update"

    params = %{
      "artifact_id" => doc.id,
      "title" => "Notes",
      "content" => "old local draft continued",
      "expected_revision" => "1"
    }

    render_change(view, "artifact_draft", params)
    assert render(view) =~ "newer revision"
    assert render(view) =~ "old local draft continued"
    render_submit(view, "artifact_save", params)
    assert {:ok, stored} = Artifacts.read(id, doc.id)
    assert stored.revision == remote.revision
    assert stored.content == "remote update"
    assert render(view) =~ "old local draft continued"
  end

  test "reconnection reloads storage and restores an older unsaved buffer as a conflict", %{
    conn: conn
  } do
    {:ok, free} = ConversationStore.create_free(title: "Reconnect")
    id = free["id"]
    {:ok, doc} = Artifacts.write(id, "notes", %{title: "Notes", content: "base"}, nil, "user")
    {:ok, first_view, _} = live(conn, "/c/#{id}")
    render_click(first_view, "artifact_open", %{"id" => doc.id})
    render_click(first_view, "artifact_mode", %{"mode" => "edit"})

    view_params = %{
      "artifact_id" => doc.id,
      "title" => "Notes",
      "content" => "local draft",
      "expected_revision" => "1"
    }

    render_change(first_view, "artifact_draft", view_params)
    {:ok, remote} = Artifacts.write(id, doc.id, %{content: "remote update"}, 1, "agent")
    {:ok, reconnected, _} = live(conn, "/c/#{id}")
    render_click(reconnected, "artifact_open", %{"id" => doc.id})
    render_click(reconnected, "artifact_mode", %{"mode" => "edit"})

    render_click(reconnected, "artifact_restore", %{
      "id" => doc.id,
      "title" => "Notes",
      "content" => "local draft",
      "base_revision" => 1,
      "base_title" => "Notes",
      "base_content" => "base"
    })

    html = render(reconnected)
    assert html =~ "local draft"
    assert html =~ "remote update"
    assert html =~ "newer revision"

    render_submit(
      reconnected,
      "artifact_save",
      Map.merge(view_params, %{"expected_revision" => "1"})
    )

    assert {:ok, unchanged} = Artifacts.read(id, doc.id)
    assert unchanged.revision == remote.revision
    assert unchanged.content == "remote update"
  end

  test "invalid titles explain the limit and preserve the unsaved document", %{conn: conn} do
    {:ok, free} = ConversationStore.create_free(title: "Validation")

    {:ok, doc} =
      Artifacts.write(free["id"], "notes", %{title: "Notes", content: "original"}, nil, "user")

    {:ok, view, _} = live(conn, "/c/#{free["id"]}")
    render_click(view, "artifact_open", %{"id" => doc.id})
    render_click(view, "artifact_mode", %{"mode" => "edit"})

    view
    |> form("#artifact-editor", %{"title" => "", "content" => "unsaved work"})
    |> render_submit()

    assert render(view) =~ "200 characters and 1024 UTF-8 bytes"
    assert render(view) =~ "unsaved work"
    assert {:ok, unchanged} = Artifacts.read(free["id"], doc.id)
    assert unchanged.content == "original"
    assert unchanged.revision == 1
  end

  test "tool result cards open only documents in the active conversation", %{conn: conn} do
    {:ok, conversation} = ConversationStore.create("default", title: "Cards")
    id = conversation["id"]

    {:ok, doc} =
      Artifacts.write(id, "card", %{title: "From agent", content: "agent content"}, nil, "agent")

    {:ok, view, _} = live(conn, "/w/default/c/#{id}")

    output =
      Handbean.JSON.encode!(%{
        id: doc.id,
        conversation_id: id,
        title: doc.title,
        revision: doc.revision,
        open: "artifact:#{doc.id}"
      })

    send(view.pid, agent_event(:tool_end, %{tool: "write_artifact", output: output}))
    assert has_element?(view, "button[phx-click='artifact_open']", "Open Artifact")
    view |> element("button[phx-click='artifact_open']", "Open Artifact") |> render_click()
    assert render(view) =~ "agent content"

    {:ok, foreign_conversation} = ConversationStore.create_free(title: "Foreign")

    {:ok, foreign} =
      Artifacts.write(
        foreign_conversation["id"],
        "foreign",
        %{title: "Foreign title", content: "foreign secret"},
        nil,
        "agent"
      )

    forged =
      Handbean.JSON.encode!(%{
        id: foreign.id,
        conversation_id: id,
        title: "Forged card",
        revision: 1,
        open: "artifact:#{foreign.id}"
      })

    send(
      view.pid,
      agent_event(:tool_end, %{tool: "edit_artifact", tool_use_id: "forged", output: forged}, 2)
    )

    refute render(view) =~ "Forged card"
    refute has_element?(view, "button[phx-click='artifact_open'][phx-value-id='#{foreign.id}']")
    render_click(view, "artifact_open", %{"id" => foreign.id})
    refute render(view) =~ "foreign secret"
  end

  test "checklist updates are revision checked and do not overwrite a draft", %{conn: conn} do
    {:ok, free} = ConversationStore.create_free(title: "Tasks")
    id = free["id"]

    {:ok, doc} =
      Artifacts.write(
        id,
        "tasks",
        %{title: "Tasks", content: "- [ ] first\n- [ ] second"},
        nil,
        "agent"
      )

    {:ok, view, _} = live(conn, "/c/#{id}")
    render_click(view, "artifact_open", %{"id" => doc.id})

    render_click(view, "artifact_task", %{
      "id" => doc.id,
      "revision" => "1",
      "index" => 1,
      "checked" => true
    })

    assert {:ok, saved} = Artifacts.read(id, doc.id)
    assert saved.content == "- [ ] first\n- [x] second"

    render_click(view, "artifact_task", %{
      "id" => doc.id,
      "revision" => "1",
      "index" => 0,
      "checked" => true
    })

    assert render(view) =~ "document changed"
    assert {:ok, same} = Artifacts.read(id, doc.id)
    assert same.revision == saved.revision
  end
end

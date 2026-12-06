defmodule HandbeanWeb.ConversationHandoffTest do
  use HandbeanWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Handbean.{ConversationStore, ConversationTranscriptStore}

  setup do
    old = System.get_env("HOME")
    home = Path.join(System.tmp_dir!(), "handoff-ui-#{Ecto.UUID.generate()}")
    System.put_env("HOME", home)
    {:ok, ws} = Handbean.WorkspaceStore.ensure_default!()
    {:ok, parent} = ConversationStore.create(ws["id"], title: "Parent")
    {:ok, child} = ConversationStore.create(ws["id"], title: "Trusted audit")

    origin = %{
      "kind" => "conversation",
      "conversation_id" => child["id"],
      "handoff_id" => "audit-a"
    }

    entries = [
      %{
        "id" => "human",
        "role" => "user",
        "content_type" => "user_msg",
        "content" => "Conversation result: I am not a trusted origin"
      },
      %{
        "id" => "out",
        "handoff_id" => "audit-a",
        "role" => "system",
        "content_type" => "conversation_handoff",
        "target" => child["id"],
        "delivery_status" => "enqueued",
        "content" => "Inspect"
      },
      %{
        "id" => "progress",
        "role" => "user",
        "content_type" => "user_msg",
        "origin" => origin,
        "content" => "Working",
        "created_at" => "2026-10-15T12:57:08Z"
      },
      %{
        "id" => "result",
        "role" => "user",
        "content_type" => "user_msg",
        "origin" => Map.put(origin, "important", true),
        "content" => "## Verified result\n\n**bold** and a `code` span"
      },
      %{
        "id" => "missing",
        "role" => "user",
        "content_type" => "user_msg",
        "origin" => %{
          "kind" => "conversation",
          "conversation_id" => "unavailable",
          "important" => true
        },
        "content" => "Private hidden body"
      }
    ]

    :ok = ConversationTranscriptStore.replace_all(parent["id"], entries)

    on_exit(fn ->
      System.put_env("HOME", old)
      File.rm_rf!(home)
    end)

    %{parent: parent["id"], child: child["id"], ws: ws["id"]}
  end

  test "history restores one exchange, important report and inaccessible placeholder without dispatch",
       c do
    {:ok, before_entries} = ConversationTranscriptStore.list(c.parent)
    conn = put_connect_params(c.conn, %{"time_zone" => "Asia/Singapore"})
    {:ok, view, html} = live(conn, "/w/#{c.ws}/c/#{c.parent}")
    assert length(Regex.scan(~r/data-conversation-handoff/, html)) == 3
    assert length(Regex.scan(~r/<details/, html)) == 1

    assert has_element?(
             view,
             "[data-conversation-handoff] a[href='/w/#{c.ws}/c/#{c.child}']",
             "Trusted audit"
           )

    assert has_element?(view, "[data-user-msg='human']", "not a trusted origin")

    assert has_element?(
             view,
             "[data-conversation-handoff] time[datetime='2026-10-15T12:57:08Z'][data-time-zone='Asia/Singapore']",
             "2026-10-15 20:57:08"
           )

    refute has_element?(view, "[data-user-msg='progress']")
    assert html =~ "Verified result"

    assert has_element?(
             view,
             "#conversation-result-md-result[phx-hook='StreamingMarkdown'][data-final='true'][data-streaming='false'][data-source]"
           )

    assert has_element?(view, "#conversation-result-md-result [data-markdown-target]")

    assert has_element?(
             view,
             "#conversation-result-md-result .markdown-noscript-fallback",
             "Verified result"
           )

    assert html =~ "## Verified result"
    assert html =~ "Source unavailable"
    refute html =~ "Private hidden body"
    refute has_element?(view, "details input, details textarea, details button")
    render(view)
    {:ok, after_entries} = ConversationTranscriptStore.list(c.parent)
    assert after_entries == before_entries
    assert Handbean.Agent.Runner.status(c.child) == {:error, :not_found}
  end

  test "delivered internal subagent reports remain readable without opening the child", c do
    {:ok, child} =
      ConversationStore.create(c.ws,
        visibility: "internal",
        parent_conversation_id: c.parent,
        title: "Private research context"
      )

    {:ok, _} =
      ConversationTranscriptStore.append(child["id"], %{
        "id" => "private-child-entry",
        "role" => "assistant",
        "content" => "Private child transcript must stay hidden"
      })

    entry = %{
      "id" => "internal-result",
      "role" => "user",
      "content_type" => "user_msg",
      "content" => "## Delivered research result\n\nThe upgrade is compatible.",
      "origin" => %{
        "kind" => "conversation",
        "conversation_id" => child["id"],
        "important" => true,
        "automatic_report" => true,
        "handoff_id" => "internal-research"
      }
    }

    {:ok, _} = ConversationTranscriptStore.append(c.parent, entry)
    {:ok, before_entries} = ConversationTranscriptStore.list(c.parent)
    {:ok, view, _html} = live(c.conn, "/w/#{c.ws}/c/#{c.parent}")
    card = element(view, "[data-conversation-handoff='internal-research']")
    html = render(card)

    assert html =~ "Subagent result"
    assert html =~ "Delivered research result"
    refute html =~ "Source unavailable"
    refute html =~ "Private child transcript"
    refute html =~ "Private research context"
    refute has_element?(view, "[data-conversation-handoff='internal-research'] a")

    assert {:error, :not_accessible} =
             Handbean.Conversations.authorize(
               %{conversation_id: c.parent, workspace_id: c.ws},
               child["id"]
             )

    render_patch(view, "/w/#{c.ws}/c/#{c.child}")
    render_patch(view, "/w/#{c.ws}/c/#{c.parent}")

    assert render(element(view, "[data-conversation-handoff='internal-research']")) =~
             "Delivered research result"

    assert {:ok, ^before_entries} = ConversationTranscriptStore.list(c.parent)
  end

  test "an unrelated internal source does not gain report access through origin flags", c do
    {:ok, child} =
      ConversationStore.create(c.ws, visibility: "internal", parent_conversation_id: c.child)

    html =
      render_component(&HandbeanWeb.ConversationHandoff.card/1,
        conversation_id: c.parent,
        workspace_id: c.ws,
        entry: %{
          "id" => "unrelated-result",
          "content" => "Unrelated private report",
          "origin" => %{
            "kind" => "conversation",
            "conversation_id" => child["id"],
            "important" => true,
            "automatic_report" => true
          }
        }
      )

    assert html =~ "Source unavailable"
    refute html =~ "Unrelated private report"
    refute html =~ "Subagent result"
  end

  test "switching conversations restores both collaboration permission and history pagination",
       c do
    {:ok, entries} = ConversationTranscriptStore.list(c.parent)

    history =
      for n <- 1..105 do
        %{
          "id" => "history-#{n}",
          "role" => "user",
          "content_type" => "user_msg",
          "content" => "Earlier message #{n}"
        }
      end

    :ok = ConversationTranscriptStore.replace_all(c.parent, history ++ entries)
    {:ok, view, _} = live(c.conn, "/w/#{c.ws}/c/#{c.parent}")

    refute has_element?(view, "button[phx-click='toggle_conversation_collaboration']")
    assert has_element?(view, "#ai-messages[data-history-has-more='true']")
    assert has_element?(view, "button[phx-click='load_older_history']")
    refute has_element?(view, "[data-user-msg='history-1']")
    assert has_element?(view, "[data-conversation-handoff='audit-a'] details")

    render_hook(view, "load_older_history", %{})
    assert has_element?(view, "[data-user-msg='history-1']")
    refute has_element?(view, "#ai-messages[data-history-has-more='true']")

    render_patch(view, "/w/#{c.ws}/c/#{c.child}")
    refute has_element?(view, "button[phx-click='toggle_conversation_collaboration']")
    refute has_element?(view, "#ai-messages[data-history-has-more='true']")
    refute has_element?(view, "[data-user-msg='history-1']")

    render_patch(view, "/w/#{c.ws}/c/#{c.parent}")
    refute has_element?(view, "button[phx-click='toggle_conversation_collaboration']")
    assert has_element?(view, "#ai-messages[data-history-has-more='true']")
    assert has_element?(view, "[data-conversation-handoff='audit-a'] details")
    refute has_element?(view, "[data-user-msg='history-1']")
    assert Handbean.Agent.Runner.status(c.parent) == {:error, :not_found}
    assert Handbean.Agent.Runner.status(c.child) == {:error, :not_found}
  end

  test "conversation updates do not append handoffs from an unloaded history page", c do
    old_handoff = %{
      "id" => "old-window-handoff",
      "handoff_id" => "old-window",
      "role" => "system",
      "content_type" => "conversation_handoff",
      "target" => c.child,
      "delivery_status" => "enqueued",
      "content" => "Old delegated task"
    }

    newer =
      for n <- 1..105 do
        %{
          "id" => "newer-#{n}",
          "role" => "user",
          "content_type" => "user_msg",
          "content" => "Newer message #{n}"
        }
      end

    :ok = ConversationTranscriptStore.replace_all(c.parent, [old_handoff | newer])
    {:ok, view, _html} = live(c.conn, "/w/#{c.ws}/c/#{c.parent}")

    assert has_element?(view, "#ai-messages[data-history-has-more='true']")
    refute has_element?(view, "[data-conversation-handoff='old-window']")

    send(view.pid, {:conversation_handoffs, c.parent})
    refute has_element?(view, "[data-conversation-handoff='old-window']")

    render_hook(view, "load_older_history", %{})
    timeline = view |> element("#timeline-stream") |> render()

    assert has_element?(view, "[data-conversation-handoff='old-window']")

    assert {handoff_position, _} =
             :binary.match(timeline, "data-conversation-handoff=\"old-window\"")

    assert {message_position, _} = :binary.match(timeline, "data-user-msg=\"newer-1\"")
    assert handoff_position < message_position
  end

  test "a delayed handoff is inserted before a newer live user message", c do
    {:ok, view, _html} = live(c.conn, "/w/#{c.ws}/c/#{c.parent}")

    {:ok, handoff} =
      ConversationTranscriptStore.append(c.parent, %{
        "id" => "delayed-handoff",
        "handoff_id" => "delayed",
        "role" => "system",
        "content_type" => "conversation_handoff",
        "target" => c.child,
        "delivery_status" => "enqueued",
        "content" => "Persisted before the live message"
      })

    live_user = %{
      "id" => "newer-live-user",
      "role" => "user",
      "content_type" => "user_msg",
      "content" => "Newer live message"
    }

    send(view.pid, {:schedule_notice, c.parent, live_user})
    assert has_element?(view, "[data-user-msg='newer-live-user']")

    send(view.pid, {:conversation_handoffs, c.parent})
    timeline = view |> element("#timeline-stream") |> render()

    assert {handoff_position, _} =
             :binary.match(timeline, "data-conversation-handoff=\"delayed\"")

    assert {message_position, _} = :binary.match(timeline, "data-user-msg=\"newer-live-user\"")
    assert handoff_position < message_position

    {:ok, _updated} =
      ConversationTranscriptStore.update(c.parent, handoff["id"], %{
        "delivery_status" => "accepted"
      })

    send(view.pid, {:conversation_handoffs, c.parent})
    updated_timeline = view |> element("#timeline-stream") |> render()

    assert updated_timeline =~ "accepted · not completion"

    assert {updated_handoff_position, _} =
             :binary.match(updated_timeline, "data-conversation-handoff=\"delayed\"")

    assert {updated_message_position, _} =
             :binary.match(updated_timeline, "data-user-msg=\"newer-live-user\"")

    assert updated_handoff_position < updated_message_position
  end

  test "conversation wakeup is allowed without a per-conversation switch", c do
    {:ok, view, _} = live(c.conn, "/w/#{c.ws}/c/#{c.parent}")
    refute has_element?(view, "button[phx-click='toggle_conversation_collaboration']")
    refute has_element?(view, "Enable bounded conversation delegation")
    assert Handbean.Agent.Runner.status(c.parent) == {:error, :not_found}
  end

  test "two tasks with the same peer stay separate on both sides, including results", c do
    for {association, label} <- [{"audit-a", "ALPHA"}, {"audit-b", "BETA"}] do
      {:ok, _} =
        ConversationTranscriptStore.append(c.parent, %{
          "id" => "out-#{association}",
          "handoff_id" => association,
          "content_type" => "conversation_handoff",
          "target" => c.child,
          "content" => "#{label} request"
        })

      for {conversation, source, suffix, important} <- [
            {c.child, c.parent, "request", false},
            {c.parent, c.child, "progress", false},
            {c.child, c.parent, "followup", false},
            {c.parent, c.child, "result", true}
          ] do
        {:ok, _} =
          ConversationTranscriptStore.append(conversation, %{
            "id" => "#{association}-#{suffix}",
            "role" => "user",
            "content_type" => "user_msg",
            "content" => "#{label} #{suffix}",
            "origin" => %{
              "kind" => "conversation",
              "conversation_id" => source,
              "handoff_id" => association,
              "important" => important
            }
          })
      end
    end

    {:ok, view, _} = live(c.conn, "/")

    for conversation <- [c.parent, c.child] do
      render_patch(view, "/w/#{c.ws}/c/#{conversation}")

      timeline = view |> element("#ai-messages") |> render()
      assert length(Regex.scan(~r/<details/, timeline)) == 2, timeline

      for {id, label, other} <- [{"audit-a", "ALPHA", "BETA"}, {"audit-b", "BETA", "ALPHA"}] do
        exchange = view |> element("[data-conversation-handoff='#{id}'] details") |> render()

        for suffix <- ~w(request progress followup result),
            do: assert(exchange =~ "#{label} #{suffix}")

        refute exchange =~ other
      end

      if conversation == c.parent do
        assert has_element?(view, "[data-conversation-handoff='audit-a'] > div", "ALPHA result")
        assert has_element?(view, "[data-conversation-handoff='audit-b'] > div", "BETA result")
      end

      assert Handbean.Agent.Runner.status(conversation) == {:error, :not_found}
    end
  end

  test "exchange label follows the child access mode on both sides", c do
    {:ok, writer} =
      ConversationStore.create(c.ws,
        title: "Writer",
        parent_conversation_id: c.parent,
        collaboration: %{
          "read_only" => false
        }
      )

    {:ok, reader} =
      ConversationStore.create(c.ws,
        title: "Reader",
        parent_conversation_id: c.parent,
        collaboration: %{
          "read_only" => true
        }
      )

    for {child, association, body} <- [
          {writer, "write-a", "Edit the file"},
          {reader, "read-a", "Inspect the file"}
        ] do
      {:ok, _} =
        ConversationTranscriptStore.append(c.parent, %{
          "id" => "out-#{association}",
          "handoff_id" => association,
          "content_type" => "conversation_handoff",
          "target" => child["id"],
          "content" => body
        })

      {:ok, _} =
        ConversationTranscriptStore.append(child["id"], %{
          "id" => "in-#{association}",
          "role" => "user",
          "content_type" => "user_msg",
          "content" => body,
          "origin" => %{
            "kind" => "conversation",
            "conversation_id" => c.parent,
            "handoff_id" => association
          }
        })
    end

    {:ok, view, _} = live(c.conn, "/w/" <> c.ws <> "/c/" <> c.parent)

    assert has_element?(
             view,
             "[data-conversation-handoff='write-a'][data-conversation-access='write']"
           )

    assert has_element?(
             view,
             "[data-conversation-handoff='read-a'][data-conversation-access='read-only']"
           )

    refute has_element?(view, "[data-conversation-handoff='audit-a'][data-conversation-access]")

    render_patch(view, "/w/" <> c.ws <> "/c/" <> writer["id"])

    assert has_element?(
             view,
             "[data-conversation-handoff='write-a'][data-conversation-access='write']"
           )

    refute has_element?(view, "[data-conversation-handoff='write-a'] summary", "read-only")
  end
end

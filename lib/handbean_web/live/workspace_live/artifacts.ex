defmodule HandbeanWeb.WorkspaceLive.Artifacts do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]
  use Gettext, backend: Handbean.Gettext

  alias HandbeanWeb.WorkspaceLive.Composer

  def refresh(socket) do
    conversation_id = socket.assigns[:current_conversation_id]
    states = socket.assigns[:artifact_states] || %{}

    previous =
      Map.get(states, conversation_id, %{
        documents: %{},
        selected: nil,
        mode: :rendered,
        error: nil
      })

    state =
      if is_binary(conversation_id) do
        case Handbean.Artifacts.list(conversation_id) do
          {:ok, artifacts} ->
            merge_documents(previous, artifacts)

          {:error, reason} ->
            if reason in [:conversation_not_found, :conversation_pending_delete] do
              %{
                documents: %{},
                selected: nil,
                mode: :rendered,
                error: gettext("This conversation is no longer available.")
              }
            else
              %{previous | error: gettext("Unable to load documents.")}
            end
        end
      else
        %{documents: %{}, selected: nil, mode: :rendered, error: nil}
      end

    socket
    |> assign(:artifact_states, Map.put(states, conversation_id, state))
    |> assign(:artifacts, state)
  end

  def changed(socket, %{conversation_id: conversation_id, artifact_id: id, revision: revision}) do
    if conversation_id == socket.assigns[:current_conversation_id] and
         is_nil(socket.assigns[:new_conversation_draft]) do
      state = socket.assigns.artifacts
      previous = state.documents[id]
      new? = revision == 1 and is_nil(previous)
      stale? = previous && is_integer(revision) && revision <= previous.server.revision

      idle? =
        is_nil(state.selected) and socket.assigns[:right_panel_collapsed] and
          not socket.assigns[:mobile_right_panel_open] and
          Enum.all?(state.documents, fn {_id, doc} -> not dirty?(doc) end)

      socket = if stale?, do: socket, else: refresh(socket)
      current = socket.assigns.artifacts.documents[id]

      cond do
        stale? ->
          socket

        new? and idle? and match?(%{server: %{revision: 1}}, current) ->
          handle("artifact_open", %{"id" => id}, socket)

        current && (is_nil(previous) or current.server.revision > previous.server.revision) ->
          notice =
            gettext("%{title} updated to revision %{revision}.",
              title: current.server.title,
              revision: current.server.revision
            )

          change_state(socket, &Map.put(&1, :notice, notice))

        true ->
          socket
      end
    else
      socket
    end
  end

  def changed(socket, _payload), do: socket

  def handle("artifact_create", _params, socket) do
    conversation_id = socket.assigns[:current_conversation_id]
    slug = "document-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    if is_binary(conversation_id) do
      case Handbean.Artifacts.write(
             conversation_id,
             slug,
             %{title: gettext("Untitled document"), content: ""},
             nil,
             "user"
           ) do
        {:ok, artifact} ->
          socket
          |> refresh()
          |> open_document(artifact.id)
          |> change_state(&%{&1 | mode: :edit, error: nil})

        {:error, _} ->
          error(socket, gettext("Unable to create document."))
      end
    else
      error(socket, gettext("Create a conversation before adding a document."))
    end
  end

  def handle("artifact_open", %{"id" => id}, socket) when is_binary(id) do
    socket = refresh(socket)

    if Map.has_key?(socket.assigns.artifacts.documents, id) do
      socket
      |> open_document(id)
      |> assign(:right_panel_view, :artifacts)
      |> assign(:right_panel_collapsed, false)
      |> assign(:mobile_right_panel_open, true)
    else
      error(socket, gettext("Document is no longer available."))
    end
  end

  def handle("artifact_mode", %{"mode" => mode}, socket) when mode in ["edit", "rendered"] do
    change_state(socket, &%{&1 | mode: if(mode == "edit", do: :edit, else: :rendered)})
  end

  def handle(
        "artifact_draft",
        %{
          "artifact_id" => id,
          "title" => title,
          "content" => content,
          "expected_revision" => expected
        },
        socket
      )
      when is_binary(id) and is_binary(title) and is_binary(content) and is_binary(expected) do
    case Integer.parse(expected) do
      {revision, ""} when revision > 0 ->
        update_document(socket, id, fn doc ->
          if revision <= doc.base.revision do
            # If this edit arrived after a newer server patch, the old body is
            # unknown here. The older revision keeps it dirty until the client
            # restores its buffer or the user explicitly resolves the conflict.
            %{doc | title: title, draft: content, base: %{doc.base | revision: revision}}
          else
            doc
          end
        end)

      _ ->
        socket
    end
  end

  def handle(
        "artifact_restore",
        %{
          "id" => id,
          "title" => title,
          "content" => content,
          "base_revision" => revision,
          "base_title" => base_title,
          "base_content" => base_content
        },
        socket
      )
      when is_binary(id) and is_binary(title) and is_binary(content) and is_integer(revision) and
             revision > 0 and is_binary(base_title) and is_binary(base_content) do
    update_document(socket, id, fn doc ->
      cond do
        revision > doc.base.revision ->
          doc

        revision == doc.base.revision and doc.base.revision == doc.server.revision and
            (base_title != doc.base.title or base_content != doc.base.content) ->
          doc

        true ->
          base = %{doc.base | revision: revision, title: base_title, content: base_content}
          %{doc | base: base, title: title, draft: content}
      end
    end)
  end

  def handle(
        "artifact_save",
        %{
          "artifact_id" => id,
          "title" => title,
          "content" => content,
          "expected_revision" => expected
        },
        socket
      )
      when is_binary(id) and is_binary(title) and is_binary(content) and is_binary(expected) do
    socket =
      handle(
        "artifact_draft",
        %{
          "artifact_id" => id,
          "title" => title,
          "content" => content,
          "expected_revision" => expected
        },
        socket
      )

    state = socket.assigns.artifacts

    case {state.selected, state.documents[id], Integer.parse(expected)} do
      {^id, %{base: %{revision: revision} = base}, {revision, ""}} ->
        case Handbean.Artifacts.write(
               socket.assigns.current_conversation_id,
               id,
               %{title: title, content: content},
               base.revision,
               "user"
             ) do
          {:ok, artifact} ->
            socket
            |> update_document(id, fn doc ->
              %{
                doc
                | server: artifact,
                  base: artifact,
                  title: title,
                  draft: content,
                  confirmed_revision: artifact.revision
              }
            end)
            |> change_state(&%{&1 | error: nil})
            |> push_event("artifact-saved", %{
              conversation_id: socket.assigns.current_conversation_id,
              id: id,
              title: title,
              content: content,
              revision: artifact.revision
            })
            |> refresh()

          {:error, {:revision_conflict, _}} ->
            socket
            |> refresh()
            |> error(
              gettext(
                "This document changed elsewhere. Your draft is preserved; review the latest version before saving."
              )
            )

          {:error, :invalid_title} ->
            error(
              socket,
              gettext(
                "Title must not be empty and must be at most 200 characters and 1024 UTF-8 bytes. Your draft is preserved."
              )
            )

          {:error, :content_too_large} ->
            error(socket, gettext("Document content exceeds 256 KiB. Your draft is preserved."))

          {:error, _} ->
            error(socket, gettext("Could not save the document. Your draft is preserved."))
        end

      _ ->
        error(socket, gettext("Document is no longer available."))
    end
  end

  def handle("artifact_confirm_merge", %{"id" => id, "revision" => revision}, socket) do
    case selected(socket.assigns.artifacts) do
      %{server: server, base: base} when server.id == id and is_binary(revision) ->
        if revision == Integer.to_string(server.revision) and server.revision > base.revision do
          socket
          |> update_document(id, fn doc ->
            %{doc | base: doc.server, confirmed_revision: server.revision}
          end)
          |> push_event("artifact-rebased", %{
            conversation_id: socket.assigns.current_conversation_id,
            id: id,
            revision: server.revision,
            title: server.title,
            content: server.content
          })
        else
          error(socket, gettext("The document changed again. Review the latest version."))
        end

      _ ->
        socket
    end
  end

  def handle(
        "artifact_task",
        %{"id" => id, "revision" => revision, "index" => index, "checked" => checked},
        socket
      )
      when is_binary(id) and is_binary(revision) and is_integer(index) and index >= 0 and
             is_boolean(checked) do
    case selected(socket.assigns.artifacts) do
      %{server: server, base: base} = doc when server.id == id ->
        if !dirty?(doc) and revision == Integer.to_string(base.revision) and
             server.revision == base.revision do
          case Handbean.Artifacts.set_task_checked(
                 socket.assigns.current_conversation_id,
                 id,
                 index,
                 checked,
                 base.revision,
                 "user"
               ) do
            {:ok, _} ->
              socket |> refresh() |> change_state(&%{&1 | error: nil})

            {:error, _} ->
              socket
              |> refresh()
              |> error(gettext("Could not update the checklist. Please try again."))
          end
        else
          socket
          |> refresh()
          |> error(gettext("The document changed. Review it before updating the checklist."))
        end

      _ ->
        error(socket, gettext("Document is no longer available."))
    end
  end

  def handle("artifact_ask_agent", _params, socket) do
    case selected(socket.assigns.artifacts) do
      nil ->
        socket

      doc ->
        Composer.prefill_text(
          socket,
          gettext("Please update artifact:%{id} (revision %{revision}): ",
            id: doc.server.id,
            revision: doc.server.revision
          )
        )
    end
  end

  def handle(_, _, socket), do: socket

  def selected(state), do: state.documents[state.selected]
  def dirty?(%{base: nil}), do: false

  def dirty?(doc),
    do:
      doc.title != doc.base.title or doc.draft != doc.base.content or
        doc.base.revision != doc.server.revision

  defp open_document(socket, id) do
    case Handbean.Artifacts.read(socket.assigns.current_conversation_id, id) do
      {:ok, artifact} ->
        socket
        |> update_any_document(id, &merge_document(&1, artifact))
        |> change_state(
          &(&1
            |> Map.put(:notice, nil)
            |> Map.merge(%{selected: id, mode: :rendered, error: nil}))
        )

      {:error, _} ->
        socket |> refresh() |> error(gettext("Document is no longer available."))
    end
  end

  defp merge_documents(state, artifacts) do
    documents =
      Enum.reduce(artifacts, %{}, fn summary, acc ->
        previous = state.documents[summary.id]

        doc =
          if previous && previous.base && summary.revision != previous.server.revision do
            case Handbean.Artifacts.read(summary.conversation_id, summary.id) do
              {:ok, artifact} ->
                merge_document(previous, artifact)

              {:error, reason}
              when reason in [:not_found, :conversation_not_found, :conversation_pending_delete] ->
                nil

              {:error, _} ->
                previous
            end
          else
            if previous && previous.base,
              do: previous,
              else: %{
                server: summary,
                base: nil,
                title: summary.title,
                draft: nil,
                confirmed_revision: nil
              }
          end

        if doc, do: Map.put(acc, summary.id, doc), else: acc
      end)

    selected = if Map.has_key?(documents, state.selected), do: state.selected, else: nil
    %{state | documents: documents, selected: selected}
  end

  defp merge_document(%{base: nil}, artifact), do: new_document(artifact)

  defp merge_document(previous, artifact) do
    cond do
      artifact.revision < previous.server.revision -> previous
      dirty?(previous) -> %{previous | server: artifact}
      true -> new_document(artifact)
    end
  end

  defp new_document(artifact),
    do: %{
      server: artifact,
      base: artifact,
      title: artifact.title,
      draft: artifact.content,
      confirmed_revision: nil
    }

  defp update_any_document(socket, id, fun) do
    change_state(socket, fn state ->
      if Map.has_key?(state.documents, id),
        do: %{state | documents: Map.update!(state.documents, id, fun)},
        else: state
    end)
  end

  defp update_document(socket, id, fun) do
    change_state(socket, fn state ->
      if state.selected == id and Map.has_key?(state.documents, id) do
        %{state | documents: Map.update!(state.documents, id, fun)}
      else
        state
      end
    end)
  end

  defp error(socket, message), do: change_state(socket, &%{&1 | error: message})

  defp change_state(socket, fun) do
    state = fun.(socket.assigns.artifacts)
    id = socket.assigns[:current_conversation_id]

    socket
    |> assign(:artifacts, state)
    |> assign(:artifact_states, Map.put(socket.assigns.artifact_states, id, state))
  end
end

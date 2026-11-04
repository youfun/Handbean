defmodule HandbeanProbe.HomeScreen.Artifacts do
  @moduledoc "Native projection and unsaved drafts for conversation documents."

  use Gettext, backend: HandbeanProbe.Gettext
  import Mob.Socket, only: [assign: 3]
  import HandbeanProbe.NativeUI

  alias Handbean.{Artifacts, ConversationStore}
  alias HandbeanProbe.HomeScreen.{Nav, Notice}
  alias HandbeanProbe.PendingRequests

  def entry_action(assigns) do
    workspace = assigns.workspace || %{}

    {:artifacts_open, Nav.current_conversation_id(%{assigns: assigns}), workspace["id"],
     workspace["path"], Nav.free_chat?(assigns),
     PendingRequests.generation(assigns.pending_requests, :composer)}
  end

  def handle({:tap, {:artifacts_open, _, _, _, _, _} = action}, socket) do
    if action == entry_action(socket.assigns) do
      result =
        if is_nil(socket.assigns.chat) and not Nav.free_chat?(socket) and
             not is_map(socket.assigns.workspace) do
          {:error, :workspace_unavailable}
        else
          Nav.ensure_conversation(socket)
        end

      case result do
        {:ok, socket} ->
          case current_id(socket) do
            {:ok, id} ->
              socket |> assign(:artifact_selected, nil) |> assign(:page, :artifacts) |> reload(id)

            _ ->
              unavailable(socket)
          end

        {:error, _} ->
          Notice.put_error(
            socket,
            gettext("Could not create a conversation. Your message draft is preserved.")
          )
      end
    else
      socket
    end
  end

  def handle({:tap, :artifacts_refresh}, socket) do
    case current_id(socket) do
      {:ok, id} -> reload(socket, id)
      _ -> unavailable(socket)
    end
  end

  def handle({:tap, {:artifact_open, conversation_id, artifact_id}}, socket) do
    with {:ok, ^conversation_id} <- current_id(socket),
         {:ok, artifact} <- Artifacts.read(conversation_id, artifact_id),
         true <- artifact.id == artifact_id do
      key = {conversation_id, artifact_id}

      drafts =
        Map.update(
          socket.assigns.artifact_drafts,
          key,
          draft(artifact),
          &receive_remote(&1, artifact)
        )

      socket
      |> assign(:artifact_drafts, drafts)
      |> assign(:artifact_selected, key)
      |> Notice.clear()
    else
      _ -> unavailable(socket)
    end
  end

  def handle({:tap, :artifact_list}, socket), do: assign(socket, :artifact_selected, nil)

  def handle({:tap, {:artifact_new, conversation_id}}, socket) do
    with {:ok, ^conversation_id} <- current_id(socket) do
      slug = "document-" <> Ecto.UUID.generate()

      case Artifacts.write(
             conversation_id,
             slug,
             %{title: gettext("Untitled document"), content: ""},
             nil,
             "user"
           ) do
        {:ok, artifact} ->
          socket
          |> reload(conversation_id)
          |> handle_open(conversation_id, artifact.id)

        {:error, _} ->
          Notice.put_error(
            socket,
            gettext("Could not create the document. Your message draft is preserved.")
          )
      end
    else
      _ -> unavailable(socket)
    end
  end

  def handle(
        {:change, {:artifact_field, conversation_id, artifact_id, field, seen_revision}, value},
        socket
      )
      when field in [:title, :content] and is_binary(value) and is_integer(seen_revision) do
    key = {conversation_id, artifact_id}

    if Map.has_key?(socket.assigns.artifact_drafts, key) do
      update_draft(socket, key, fn draft ->
        if draft.base.revision == seen_revision do
          Map.put(draft, field, value)
        else
          candidate = %{
            id: Ecto.UUID.generate(),
            field: field,
            value: value,
            revision: seen_revision
          }

          # Each change contains the whole field. A later snapshot supersedes the
          # earlier one; its new ID also invalidates taps from the old render.
          candidates = Enum.reject(draft.late_inputs, &(&1.field == field))
          %{draft | late_inputs: [candidate | candidates]}
        end
      end)
    else
      socket
    end
  end

  def handle({:tap, {:artifact_save, conversation_id, artifact_id, seen_revision}}, socket)
      when is_integer(seen_revision) do
    key = {conversation_id, artifact_id}

    with {:ok, ^conversation_id} <- current_id(socket),
         ^key <- socket.assigns.artifact_selected,
         %{base: %{revision: ^seen_revision} = base, late_inputs: []} = draft <-
           Map.get(socket.assigns.artifact_drafts, key) do
      attrs = %{title: draft.title, content: draft.content}

      case Artifacts.write(conversation_id, artifact_id, attrs, base.revision, "user") do
        {:ok, saved} ->
          socket
          |> update_draft(key, fn current -> saved_draft(current, draft, saved) end)
          |> Notice.clear()
          |> reload(conversation_id)

        {:error, {:revision_conflict, _}} ->
          socket |> reload(conversation_id) |> conflict()

        {:error, :invalid_title} ->
          Notice.put_error(
            socket,
            gettext(
              "Title must be nonempty, at most 200 characters and at most 1024 UTF-8 bytes. Your draft is preserved."
            )
          )

        {:error, :content_too_large} ->
          Notice.put_error(
            socket,
            gettext("Document content must be at most 256 KiB. Your draft is preserved.")
          )

        {:error, _} ->
          error(socket)
      end
    else
      _ ->
        if current_id(socket) == {:ok, conversation_id} and
             socket.assigns.artifact_selected == key do
          socket |> reload(conversation_id) |> conflict()
        else
          unavailable(socket)
        end
    end
  end

  def handle(
        {:tap, {:artifact_late_input, conversation_id, artifact_id, candidate_id, action}},
        socket
      )
      when action in [:apply, :discard] do
    key = {conversation_id, artifact_id}

    with {:ok, ^conversation_id} <- current_id(socket),
         ^key <- socket.assigns.artifact_selected,
         %{late_inputs: candidates} <- Map.get(socket.assigns.artifact_drafts, key),
         %{field: field, value: value} <- Enum.find(candidates, &(&1.id == candidate_id)) do
      update_draft(socket, key, fn draft ->
        draft = %{draft | late_inputs: Enum.reject(draft.late_inputs, &(&1.id == candidate_id))}
        if action == :apply, do: Map.put(draft, field, value), else: draft
      end)
    else
      _ -> unavailable(socket)
    end
  end

  def handle({:tap, {:artifact_rebase, conversation_id, artifact_id, seen_revision}}, socket)
      when is_integer(seen_revision) do
    key = {conversation_id, artifact_id}

    with {:ok, ^conversation_id} <- current_id(socket),
         ^key <- socket.assigns.artifact_selected,
         %{remote: %{revision: ^seen_revision}} <- Map.get(socket.assigns.artifact_drafts, key),
         {:ok, artifact} <- Artifacts.read(conversation_id, artifact_id) do
      if artifact.revision == seen_revision do
        socket
        |> update_draft(key, &%{&1 | base: artifact, remote: artifact, reviewing: true})
        |> Notice.clear()
      else
        socket |> reload(conversation_id) |> conflict()
      end
    else
      _ -> unavailable(socket)
    end
  end

  def handle(
        {:tap, {:artifact_task, conversation_id, artifact_id, index, checked, seen_revision}},
        socket
      )
      when is_integer(index) and is_boolean(checked) and is_integer(seen_revision) do
    key = {conversation_id, artifact_id}

    with {:ok, ^conversation_id} <- current_id(socket),
         ^key <- socket.assigns.artifact_selected,
         %{
           base: %{revision: ^seen_revision},
           remote: %{revision: ^seen_revision},
           late_inputs: []
         } = draft <-
           Map.get(socket.assigns.artifact_drafts, key),
         false <- dirty?(draft) do
      case Artifacts.set_task_checked(
             conversation_id,
             artifact_id,
             index,
             checked,
             seen_revision,
             "user"
           ) do
        {:ok, _saved} -> socket |> Notice.clear() |> reload(conversation_id)
        {:error, {:revision_conflict, _}} -> socket |> reload(conversation_id) |> conflict()
        {:error, _} -> error(socket)
      end
    else
      _ ->
        if current_id(socket) == {:ok, conversation_id} and
             socket.assigns.artifact_selected == key do
          socket |> reload(conversation_id) |> conflict()
        else
          unavailable(socket)
        end
    end
  end

  def handle({event, %{conversation_id: id}}, socket) when event == :artifact_updated,
    do: refresh_event(socket, id)

  def handle({:conversation_updated, id}, socket), do: refresh_event(socket, id)

  def handle({:conversations_pending_delete, ids}, socket) when is_list(ids) do
    drafts = Map.reject(socket.assigns.artifact_drafts, fn {{id, _}, _} -> id in ids end)
    socket = assign(socket, :artifact_drafts, drafts)

    if Nav.current_conversation_id(socket) in ids do
      socket
      |> assign(:artifact_selected, nil)
      |> assign(:artifact_list, [])
      |> assign(:page, :chat)
    else
      socket
    end
  end

  def handle(_, socket), do: socket

  defp refresh_event(socket, id) do
    if Nav.current_conversation_id(socket) == id and socket.assigns.page == :artifacts do
      case current_id(socket) do
        {:ok, ^id} ->
          reload(socket, id)

        _ ->
          socket |> assign(:artifact_selected, nil) |> assign(:artifact_list, []) |> unavailable()
      end
    else
      socket
    end
  end

  def render(a) do
    case a.artifact_selected do
      {conversation_id, artifact_id} = key ->
        case Map.get(a.artifact_drafts, key) do
          nil -> list(a)
          draft -> editor(conversation_id, artifact_id, draft)
        end

      _ ->
        list(a)
    end
  end

  defp list(a) do
    conversation_id = Nav.current_conversation_id(%{assigns: a})

    scroll(
      [
        row([
          button(gettext("New document"), {:artifact_new, conversation_id}),
          button(gettext("Refresh"), :artifacts_refresh)
        ]),
        if(a.artifact_list == [], do: text(gettext("No documents yet."), padding_top: 16))
      ] ++
        Enum.map(a.artifact_list, fn artifact ->
          list_row(
            "#{artifact.title} · v#{artifact.revision}",
            {:artifact_open, conversation_id, artifact.id}
          )
        end)
    )
  end

  defp editor(conversation_id, artifact_id, draft) do
    tag = fn field ->
      {:artifact_field, conversation_id, artifact_id, field, draft.base.revision}
    end

    diverged? = draft.remote.revision != draft.base.revision
    show_remote? = diverged? or draft.reviewing

    scroll([
      button(gettext("Documents"), :artifact_list),
      text(
        gettext("Version %{version} · Last edited by %{editor}",
          version: draft.remote.revision,
          editor: editor_name(draft.remote.last_edited_by)
        ),
        padding_top: 12
      ),
      text(gettext("Draft based on version %{version}", version: draft.base.revision),
        text_color: color(:muted)
      ),
      if(dirty?(draft), do: text(gettext("Unsaved draft"), text_color: color(:muted))),
      if(diverged?,
        do:
          text(gettext("The document changed elsewhere. Your draft is preserved."),
            text_color: color(:danger)
          )
      ),
      if(show_remote?, do: text(gettext("Latest server version"), padding_top: 12)),
      if(show_remote?,
        do:
          text(draft.remote.title <> "\n\n" <> draft.remote.content,
            markdown: true,
            selectable: true
          )
      ),
      if(diverged?,
        do:
          button(
            gettext("Use the displayed version as the base and keep my draft"),
            {:artifact_rebase, conversation_id, artifact_id, draft.remote.revision}
          )
      ),
      late_inputs(conversation_id, artifact_id, draft.late_inputs),
      field(gettext("Title"), draft.title, tag.(:title)),
      field(gettext("Markdown"), draft.content, tag.(:content), multiline: true, min_height: 180),
      button(
        gettext("Save document"),
        {:artifact_save, conversation_id, artifact_id, draft.base.revision}
      ),
      text(gettext("Preview"), padding_top: 16),
      text(draft.content, markdown: true, selectable: true),
      tasks(conversation_id, artifact_id, draft)
    ])
  end

  defp editor_name("user"), do: gettext("User")
  defp editor_name("agent"), do: gettext("Agent")
  defp editor_name(other), do: other

  defp late_inputs(_conversation_id, _artifact_id, []), do: nil

  defp late_inputs(conversation_id, artifact_id, candidates) do
    node(:column, [fill_width: true], [
      text(gettext("An earlier screen sent an edit. Review it before saving."))
      | Enum.map(candidates, fn candidate ->
          node(:column, [fill_width: true], [
            text(
              gettext("Earlier edit: %{field} · version %{version}",
                field:
                  if(candidate.field == :title, do: gettext("Title"), else: gettext("Markdown")),
                version: candidate.revision
              )
            ),
            text(candidate.value, selectable: true),
            if(oversized_candidate?(candidate),
              do:
                text(gettext("This text exceeds the document limit. Shorten it before saving."),
                  text_color: color(:danger)
                )
            ),
            button(
              gettext("Use this edit"),
              {:artifact_late_input, conversation_id, artifact_id, candidate.id, :apply}
            ),
            button(
              gettext("Discard this edit"),
              {:artifact_late_input, conversation_id, artifact_id, candidate.id, :discard}
            )
          ])
        end)
    ])
  end

  defp oversized_candidate?(%{field: :content, value: value}), do: byte_size(value) > 256 * 1024

  defp oversized_candidate?(%{field: :title, value: value}),
    do: not String.valid?(value) or String.length(value) > 200 or byte_size(value) > 1024

  defp tasks(conversation_id, artifact_id, draft) do
    case Artifacts.task_items(draft.content) do
      {:ok, []} ->
        nil

      {:ok, tasks} ->
        node(
          :column,
          [fill_width: true, padding_top: 12],
          [text(gettext("Checklist"))] ++
            Enum.map(tasks, fn task ->
              label = if task.checked, do: "☑ " <> task.text, else: "☐ " <> task.text

              button(
                label,
                {:artifact_task, conversation_id, artifact_id, task.index, not task.checked,
                 draft.base.revision},
                fill_width: true,
                text_align: "left"
              )
            end)
        )

      {:error, _} ->
        nil
    end
  end

  defp reload(socket, conversation_id) do
    with {:ok, ^conversation_id} <- current_id(socket),
         {:ok, artifacts} <- Artifacts.list(conversation_id) do
      socket = assign(socket, :artifact_list, artifacts)

      case socket.assigns.artifact_selected do
        {^conversation_id, artifact_id} = key ->
          case Artifacts.read(conversation_id, artifact_id) do
            {:ok, artifact} -> update_draft(socket, key, &receive_remote(&1, artifact))
            _ -> socket |> assign(:artifact_selected, nil) |> unavailable()
          end

        _ ->
          socket
      end
    else
      _ ->
        socket |> assign(:artifact_selected, nil) |> assign(:artifact_list, []) |> unavailable()
    end
  end

  defp current_id(socket) do
    case socket.assigns.chat do
      %{conversation: %{"id" => id, "workspace_id" => workspace_id}} ->
        with {:ok, conversation} <- ConversationStore.get(id, include_timeline?: false),
             true <- conversation["workspace_id"] == workspace_id,
             true <-
               ConversationStore.free?(conversation) or
                 match?(%{"id" => ^workspace_id}, socket.assigns.workspace) do
          {:ok, id}
        else
          _ -> {:error, :not_found}
        end

      _ ->
        {:error, :not_found}
    end
  end

  defp draft(artifact),
    do: %{
      base: artifact,
      remote: artifact,
      title: artifact.title,
      content: artifact.content,
      reviewing: false,
      late_inputs: []
    }

  defp dirty?(draft), do: draft.title != draft.base.title or draft.content != draft.base.content

  defp receive_remote(draft, artifact) do
    if dirty?(draft) or draft.late_inputs != [],
      do: %{draft | remote: artifact},
      else: draft(artifact)
  end

  defp saved_draft(current, sent, saved) do
    if current.title == sent.title and current.content == sent.content,
      do: draft(saved),
      else: %{current | base: saved, remote: saved}
  end

  defp update_draft(socket, key, fun) do
    assign(socket, :artifact_drafts, Map.update!(socket.assigns.artifact_drafts, key, fun))
  end

  defp handle_open(socket, conversation_id, artifact_id),
    do: handle({:tap, {:artifact_open, conversation_id, artifact_id}}, socket)

  defp unavailable(socket),
    do: Notice.put_error(socket, gettext("The conversation or document is unavailable."))

  defp error(socket),
    do: Notice.put_error(socket, gettext("Could not save the document. Your draft is preserved."))

  defp conflict(socket),
    do:
      Notice.put_error(
        socket,
        gettext("The document changed elsewhere. Your draft is preserved.")
      )
end

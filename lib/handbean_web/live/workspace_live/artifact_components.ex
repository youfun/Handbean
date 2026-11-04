defmodule HandbeanWeb.WorkspaceLive.ArtifactComponents do
  @moduledoc false
  use HandbeanWeb, :html

  alias HandbeanWeb.WorkspaceLive.Artifacts

  attr :state, :map, required: true
  attr :conversation_id, :any, required: true
  attr :free_draft?, :boolean, default: false

  def panel(assigns) do
    document = Artifacts.selected(assigns.state)

    tasks =
      if assigns.state.mode == :rendered && document && !Artifacts.dirty?(document) &&
           document.server.revision == document.base.revision do
        case Handbean.Artifacts.task_items(document.server.content) do
          {:ok, items} -> items
          _ -> []
        end
      else
        []
      end

    assigns =
      assigns |> assign(:document, document) |> assign(:tasks_json, Handbean.JSON.encode!(tasks))

    ~H"""
    <section class="artifact-panel flex-1 min-h-0" aria-label={gettext("Artifacts")}>
      <div class="artifact-list-header">
        <strong>{gettext("Documents")}</strong>
        <button
          type="button"
          phx-click="artifact_create"
          disabled={is_nil(@conversation_id) and !@free_draft?}
        >{gettext("New document")}</button>
      </div>
      <p :if={is_nil(@conversation_id) and !@free_draft?}>
        {gettext("Select a conversation to create a document.")}
      </p>
      <div
        :if={map_size(@state.documents) > 0}
        class="artifact-list"
        aria-label={gettext("Documents")}
      >
        <button
          :for={{id, doc} <- Enum.sort_by(@state.documents, fn {_id, doc} -> doc.server.title end)}
          type="button"
          phx-click="artifact_open"
          phx-value-id={id}
          aria-pressed={to_string(@state.selected == id)}
        >
          {doc.server.title}<span :if={Artifacts.dirty?(doc)}> •</span>
        </button>
      </div>
      <p :if={@state[:notice]} role="status" class="artifact-notice">{@state[:notice]}</p>
      <p :if={@state.error} role="alert" class="artifact-error">{@state.error}</p>
      <div :if={@document} class="artifact-document flex-1 min-h-0">
        <div class="artifact-toolbar">
          <span>{gettext("Revision %{revision}", revision: @document.server.revision)} · {@document.server.last_edited_by}</span>
          <button type="button" phx-click="artifact_ask_agent">{gettext("Ask Agent to edit")}</button>
          <button
            type="button"
            phx-click="artifact_mode"
            phx-value-mode="rendered"
            aria-pressed={to_string(@state.mode == :rendered)}
          >{gettext("Rendered")}</button>
          <button
            type="button"
            phx-click="artifact_mode"
            phx-value-mode="edit"
            aria-pressed={to_string(@state.mode == :edit)}
          >{gettext("Edit")}</button>
        </div>
        <div
          :if={@document.server.revision > @document.base.revision}
          role="status"
          class="artifact-conflict"
        >
          <p>
            {gettext(
              "A newer revision is available. Your draft is preserved. Compare the latest version and merge its changes into your draft before confirming."
            )}
          </p>
          <details>
            <summary>{gettext("View latest server version")}</summary>
            <p>{@document.server.title}</p>
            <pre class="artifact-latest">{@document.server.content}</pre>
          </details>
          <button
            type="button"
            phx-click="artifact_confirm_merge"
            phx-value-id={@document.server.id}
            phx-value-revision={@document.server.revision}
          >{gettext("I merged the latest changes into my draft")}</button>
        </div>
        <form
          :if={@state.mode == :edit}
          id="artifact-editor"
          data-conversation-id={@conversation_id}
          data-artifact-id={@document.server.id}
          data-base-revision={@document.base.revision}
          data-base-title={@document.base.title}
          data-base-content={@document.base.content}
          data-confirmed-revision={@document.confirmed_revision}
          phx-change="artifact_draft"
          phx-submit="artifact_save"
          class="artifact-editor"
          phx-hook="ArtifactEditor"
        >
          <input type="hidden" name="artifact_id" value={@document.server.id} />
          <input type="hidden" name="expected_revision" value={@document.base.revision} />
          <label>{gettext("Title")}<input name="title" value={@document.title} /></label>
          <label class="artifact-content-label">{gettext("Markdown")}<textarea
            name="content"
            spellcheck="false"
          >{@document.draft}</textarea></label>
          <button type="submit">{gettext("Save")}</button>
          <small>{gettext("Unsaved drafts are kept in this tab until it is refreshed or closed.")}</small>
        </form>
        <div
          :if={@state.mode == :rendered}
          id={"artifact-preview-#{@document.server.id}"}
          class="artifact-preview markdown-body"
          phx-hook="ArtifactMarkdown"
          data-source={@document.draft}
          data-artifact-id={@document.server.id}
          data-revision={@document.base.revision}
          data-dirty={to_string(Artifacts.dirty?(@document))}
          data-tasks={@tasks_json}
        >
          <div
            id={"artifact-markdown-target-#{@document.server.id}"}
            data-markdown-target
            phx-update="ignore"
          >
            <div class="markdown-noscript-fallback">{@document.draft}</div>
          </div>
        </div>
      </div>
    </section>
    """
  end
end

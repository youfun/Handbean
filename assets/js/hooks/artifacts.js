import { createMarkdownIt, renderMarkdown } from "../streaming_markdown/render_markdown.js";
import { highlightCodeElement } from "./file_preview.js";
import { decorateMermaidBlocks, disposeMermaidBlocks, handleMermaidPreviewClick, renderMermaidBlocks } from "../streaming_markdown/mermaid_blocks.js";

export const ArtifactMarkdown = {
  mounted() {
    this.click = (event) => {
      handleMermaidPreviewClick(event);
      const checkbox = event.target.closest("input[data-task-index]");
      if (!checkbox || !this.el.contains(checkbox)) return;
      event.preventDefault();
      this.pushEvent("artifact_task", {
        id: this.el.dataset.artifactId,
        revision: this.el.dataset.revision,
        index: Number(checkbox.dataset.taskIndex),
        checked: checkbox.checked
      });
    };
    this.el.addEventListener("click", this.click);
    this.render();
  },
  updated() { this.render(); },
  destroyed() {
    disposeMermaidBlocks(this.el);
    this.el.removeEventListener("click", this.click);
  },
  render() {
    const source = this.el.dataset.source || "";
    const tasksJson = this.el.dataset.tasks || "[]";
    if (this.source === source && this.tasksJson === tasksJson) return;
    this.source = source;
    this.tasksJson = tasksJson;
    const target = this.el.querySelector("[data-markdown-target]");
    if (!target) return;
    disposeMermaidBlocks(target);
    const md = createMarkdownIt({ linkTargetBlank: true });
    const defaultImage = md.renderer.rules.image;
    md.renderer.rules.image = (tokens, index, options, env, renderer) => {
      const token = tokens[index];
      if (!/^https?:\/\//i.test(token.attrGet("src") || "")) return md.utils.escapeHtml(token.content || "");
      return defaultImage(tokens, index, options, env, renderer);
    };
    md.core.ruler.after("block", "artifact_task_lines", (state) => {
      for (const token of state.tokens) {
        if (token.type === "list_item_open" && token.map) token.attrSet("data-task-line", String(token.map[0] + 1));
      }
    });
    target.innerHTML = renderMarkdown(source, {
      markdownItInstance: md,
      sanitize: { ADD_ATTR: ["target", "data-task-line"] }
    });
    for (const link of target.querySelectorAll("a[href]")) {
      const href = link.getAttribute("href") || "";
      if (!/^(?:https?:|mailto:|#)/i.test(href)) link.replaceWith(...link.childNodes);
    }
    let tasks;
    try { tasks = JSON.parse(tasksJson); } catch (_) { tasks = []; }
    for (const task of tasks) {
      const items = target.querySelectorAll(`li[data-task-line="${Number(task.line)}"]`);
      if (items.length !== 1) continue;
      const first = items[0].firstElementChild?.tagName === "P" ? items[0].firstElementChild : items[0];
      const text = first.firstChild;
      if (!text || text.nodeType !== Node.TEXT_NODE) continue;
      const match = text.nodeValue.match(/^\[([ xX])\](?:[ \t]+|$)/);
      if (!match || (match[1].toLowerCase() === "x") !== task.checked) continue;
      const checkbox = document.createElement("input");
      checkbox.type = "checkbox";
      checkbox.checked = task.checked;
      checkbox.dataset.taskIndex = String(task.index);
      if (!task.text?.trim()) checkbox.setAttribute("aria-label", "Checklist item");
      text.nodeValue = text.nodeValue.slice(match[0].length);
      const label = document.createElement("label");
      label.className = "artifact-task-label";
      const content = document.createElement("span");
      first.insertBefore(label, text);
      while (label.nextSibling) {
        const node = label.nextSibling;
        if (node.nodeType === Node.ELEMENT_NODE && /^(UL|OL|BLOCKQUOTE|PRE|P)$/.test(node.tagName)) break;
        content.append(node);
      }
      label.append(checkbox, content);
    }
    for (const code of target.querySelectorAll("pre > code")) highlightCodeElement(code);
    decorateMermaidBlocks(target);
    renderMermaidBlocks(target);
  }
};

const buffers = new Map();

export const ArtifactEditor = {
  mounted() {
    this.lastConfirmed = this.el.dataset.confirmedRevision || "";
    this.bindDocument();
    this.input = () => {
      const existing = buffers.get(this.key);
      buffers.set(this.key, {
        id: this.el.dataset.artifactId,
        title: this.el.elements.title.value,
        content: this.el.elements.content.value,
        base_revision: existing?.base_revision ?? Number(this.el.dataset.baseRevision),
        base_title: existing?.base_title ?? this.el.dataset.baseTitle,
        base_content: existing?.base_content ?? this.el.dataset.baseContent
      });
    };
    this.el.addEventListener("input", this.input);
    this.handleEvent("artifact-saved", (saved) => {
      const key = JSON.stringify([saved.conversation_id, saved.id]);
      const buffer = buffers.get(key);
      if (!buffer || !Number.isInteger(saved.revision) || saved.revision < buffer.base_revision) return;
      if (buffer.title === saved.title && buffer.content === saved.content) {
        buffers.delete(key);
      } else {
        buffer.base_revision = saved.revision;
        buffer.base_title = saved.title;
        buffer.base_content = saved.content;
      }
    });
    this.handleEvent("artifact-rebased", (saved) => {
      const key = JSON.stringify([saved.conversation_id, saved.id]);
      const buffer = buffers.get(key);
      if (buffer && Number.isInteger(saved.revision) && saved.revision >= buffer.base_revision) {
        buffer.base_revision = saved.revision;
        buffer.base_title = saved.title;
        buffer.base_content = saved.content;
      }
    });
    this.keydown = (event) => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "s") {
        event.preventDefault();
        this.el.requestSubmit();
      }
    };
    this.el.addEventListener("keydown", this.keydown);
  },
  updated() {
    const key = JSON.stringify([this.el.dataset.conversationId, this.el.dataset.artifactId]);
    if (this.key !== key) {
      this.lastConfirmed = this.el.dataset.confirmedRevision || "";
      this.bindDocument();
      return;
    }

    const buffer = buffers.get(key);
    const confirmed = this.el.dataset.confirmedRevision || "";
    if (buffer && confirmed && confirmed !== this.lastConfirmed && confirmed === this.el.dataset.baseRevision && Number(confirmed) >= buffer.base_revision) {
      buffer.base_revision = Number(confirmed);
      buffer.base_title = this.el.dataset.baseTitle;
      buffer.base_content = this.el.dataset.baseContent;
    }
    this.lastConfirmed = confirmed;
    if (!buffer) return;
    const changedBase = Number(this.el.dataset.baseRevision) !== buffer.base_revision ||
      this.el.dataset.baseTitle !== buffer.base_title || this.el.dataset.baseContent !== buffer.base_content;
    this.applyBuffer(buffer);
    if (changedBase) this.pushEvent("artifact_restore", buffer);
  },
  reconnected() { this.bindDocument(); },
  bindDocument() {
    this.key = JSON.stringify([this.el.dataset.conversationId, this.el.dataset.artifactId]);
    const buffer = buffers.get(this.key);
    if (!buffer) return;
    this.applyBuffer(buffer);
    this.pushEvent("artifact_restore", buffer);
  },
  applyBuffer(buffer) {
    this.el.elements.title.value = buffer.title;
    this.el.elements.content.value = buffer.content;
    this.el.elements.expected_revision.value = String(buffer.base_revision);
    this.el.dataset.baseRevision = String(buffer.base_revision);
    this.el.dataset.baseTitle = buffer.base_title;
    this.el.dataset.baseContent = buffer.base_content;
  },
  destroyed() {
    this.el.removeEventListener("keydown", this.keydown);
    this.el.removeEventListener("input", this.input);
  }
};

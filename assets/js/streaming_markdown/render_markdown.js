import MarkdownIt from "markdown-it";
import createDOMPurify from "dompurify";
import { installWorkspaceFileLinks } from "./workspace_file_link.js";

export function createMarkdownIt(options = {}) {
  const md = new MarkdownIt({
    html: false,
    linkify: true,
    breaks: false,
    ...options.markdownIt
  });
  installWorkspaceFileLinks(md);

  if (options.linkTargetBlank) {
    const defaultRender = md.renderer.rules.link_open || ((tokens, idx, opts, _env, self) => self.renderToken(tokens, idx, opts));
    md.renderer.rules.link_open = (tokens, idx, opts, env, self) => {
      const token = tokens[idx];
      const targetIndex = token.attrIndex("target");
      if (targetIndex < 0) token.attrPush(["target", "_blank"]);
      else token.attrs[targetIndex][1] = "_blank";

      const relIndex = token.attrIndex("rel");
      if (relIndex < 0) token.attrPush(["rel", "noopener noreferrer"]);
      else token.attrs[relIndex][1] = "noopener noreferrer";

      return defaultRender(tokens, idx, opts, env, self);
    };
  }

  return md;
}

export const defaultMarkdownIt = createMarkdownIt();
const defaultMarkdownItLinkBlank = createMarkdownIt({ linkTargetBlank: true });
const purifierCache = new WeakMap();
const MAX_RENDER_CACHE_ENTRIES = 512;
const MAX_CACHED_MARKDOWN_LENGTH = 64 * 1024;
const renderCache = new Map();

export function renderMarkdown(markdown, options = {}) {
  const source = String(markdown ?? "");
  const cacheable =
    !options.markdownItInstance &&
    !options.markdownIt &&
    !options.sanitize &&
    !options.window &&
    source.length <= MAX_CACHED_MARKDOWN_LENGTH;

  if (cacheable) {
    const cacheKey = `${options.linkTargetBlank ? "1" : "0"}:${source}`;
    const cached = renderCache.get(cacheKey);
    if (cached !== undefined) {
      renderCache.delete(cacheKey);
      renderCache.set(cacheKey, cached);
      return cached;
    }

    const sanitized = doRenderMarkdown(source, options);
    renderCache.set(cacheKey, sanitized);
    if (renderCache.size > MAX_RENDER_CACHE_ENTRIES) {
      renderCache.delete(renderCache.keys().next().value);
    }
    return sanitized;
  }

  return doRenderMarkdown(source, options);
}

function doRenderMarkdown(source, options) {
  const md =
    options.markdownItInstance ||
    (options.markdownIt
      ? createMarkdownIt(options)
      : options.linkTargetBlank
        ? defaultMarkdownItLinkBlank
        : defaultMarkdownIt);
  const rawHtml = md.render(escapeUnsafeMarkdownUrls(source));
  const purifier = getPurifier(options.window);

  return purifier.sanitize(rawHtml, {
    USE_PROFILES: { html: true },
    FORBID_TAGS: ["script", "style", "iframe", "object", "embed", "form", "template"],
    FORBID_ATTR: ["style", "srcdoc"],
    ALLOW_DATA_ATTR: false,
    ADD_ATTR: ["target"],
    ...options.sanitize
  });
}

function escapeUnsafeMarkdownUrls(markdown) {
  return markdown.replace(/\]\(\s*((?:javascript|vbscript):[^)]*)\)/giu, "](unsafe:$1)");
}

function getPurifier(explicitWindow) {
  const candidateWindow = explicitWindow || (typeof window !== "undefined" ? window : null);
  if (!candidateWindow || !candidateWindow.document) {
    throw new Error("renderMarkdown requires a browser window/document or options.window");
  }
  let purifier = purifierCache.get(candidateWindow);
  if (!purifier) {
    purifier = createDOMPurify(candidateWindow);
    purifierCache.set(candidateWindow, purifier);
  }
  return purifier;
}

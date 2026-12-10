#if MCPServer
/// The viewer's single page. Self-contained (no external assets) so it works
/// offline and under the strict Content-Security-Policy the viewer sends.
/// Memory text is only ever written with `textContent`, never as HTML.
enum MCPMemoryViewerPage {
    static let html = #"""
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Wax memory</title>
<style>
  :root {
    color-scheme: light dark;
    --bg: #f7f7f5; --panel: #ffffff; --text: #1d1d1f; --muted: #6e6e73;
    --line: #e3e3e0; --chip: #f0f0ed; --accent: #b4690e; --danger: #c0392b;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #161616; --panel: #1f1f1f; --text: #ececec; --muted: #9a9a9f;
      --line: #2f2f2f; --chip: #2a2a2a; --accent: #e3a04a; --danger: #ff6b5b;
    }
  }
  * { box-sizing: border-box; }
  [hidden] { display: none !important; }
  body { margin: 0; background: var(--bg); color: var(--text);
    font: 14px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  header { position: sticky; top: 0; z-index: 1; background: var(--bg);
    border-bottom: 1px solid var(--line); padding: 16px 20px 12px; }
  h1 { font-size: 18px; margin: 0 0 10px; font-weight: 600; }
  h1 span { color: var(--muted); font-weight: 400; font-size: 14px; margin-left: 8px; }
  .controls { display: flex; flex-wrap: wrap; gap: 8px; }
  input, select, button { font: inherit; color: inherit; background: var(--panel);
    border: 1px solid var(--line); border-radius: 8px; padding: 6px 10px; }
  input[type=search] { flex: 1 1 260px; min-width: 200px; }
  button { cursor: pointer; }
  button:disabled { cursor: default; opacity: .5; }
  main { max-width: 960px; margin: 0 auto; padding: 16px 20px 40px; }
  .notice { padding: 12px 14px; border: 1px solid var(--line); border-radius: 10px;
    background: var(--panel); margin-bottom: 12px; }
  .notice.error { border-color: var(--danger); }
  .card { background: var(--panel); border: 1px solid var(--line); border-radius: 10px;
    padding: 12px 14px; margin-bottom: 10px; }
  .meta { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; margin-bottom: 6px;
    color: var(--muted); font-size: 12px; }
  .chip { background: var(--chip); border-radius: 999px; padding: 1px 8px; }
  .chip.host { color: var(--accent); }
  .chip.locked { color: var(--danger); }
  .spacer { flex: 1; }
  .text { white-space: pre-wrap; word-break: break-word; }
  .files { display: flex; flex-wrap: wrap; gap: 4px; margin-top: 6px; font-size: 12px; color: var(--muted); }
  .actions { display: flex; gap: 6px; }
  .actions button { padding: 2px 10px; font-size: 12px; }
  .danger { color: var(--danger); border-color: var(--danger); }
  .more { display: block; margin: 16px auto 0; }
  .id { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
</style>
</head>
<body>
<header>
  <h1>Wax memory <span id="summary"></span></h1>
  <div class="controls">
    <input type="search" id="query" placeholder="Search memory text" autocomplete="off">
    <select id="project"><option value="">All projects</option></select>
    <select id="type"><option value="">All kinds</option></select>
    <select id="host"><option value="">All hosts</option></select>
  </div>
</header>
<main>
  <div id="token-box" class="notice" hidden>
    This server needs its bearer token.
    <input type="password" id="token" placeholder="WAX_MCP_HTTP_AUTH_TOKEN" autocomplete="off">
    <button id="token-save">Use token</button>
  </div>
  <div id="error" class="notice error" hidden></div>
  <div id="list"></div>
  <button id="more" class="more" hidden>Load more</button>
</main>
<script>
(() => {
  const PAGE = 50;
  const $ = (id) => document.getElementById(id);
  const state = { offset: 0, total: 0, loading: false, seq: 0 };
  let token = sessionStorage.getItem("wax-viewer-token") || "";

  function el(tag, cls, text) {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  async function api(path, body) {
    const headers = { "Content-Type": "application/json" };
    if (token) headers["Authorization"] = "Bearer " + token;
    const res = await fetch(path, { method: "POST", headers, body: JSON.stringify(body) });
    if (res.status === 401) {
      $("token-box").hidden = false;
      throw new Error("Bearer token required");
    }
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      const message = (data.error && data.error.message) || ("HTTP " + res.status);
      throw new Error(message);
    }
    return data;
  }

  function showError(message) {
    $("error").textContent = message || "";
    $("error").hidden = !message;
  }

  function fillSelect(select, values) {
    const current = select.value;
    const first = select.options[0];
    select.replaceChildren(first);
    for (const value of values || []) {
      const option = el("option", null, value);
      option.value = value;
      select.appendChild(option);
    }
    select.value = (values || []).includes(current) ? current : "";
  }

  function filters() {
    const body = { limit: PAGE, offset: state.offset };
    const query = $("query").value.trim();
    if (query) body.query = query;
    if ($("project").value) body.project = $("project").value;
    if ($("type").value) body.memory_type = $("type").value;
    if ($("host").value) body.host = $("host").value;
    return body;
  }

  function renderCard(memory) {
    const card = el("div", "card");
    const meta = el("div", "meta");
    meta.appendChild(el("span", "chip host", memory.host || "unknown host"));
    if (memory.project) meta.appendChild(el("span", "chip", memory.project));
    if (memory.memory_type) meta.appendChild(el("span", "chip", memory.memory_type));
    if (memory.git_branch) meta.appendChild(el("span", "chip", memory.git_branch));
    if (memory.locked) meta.appendChild(el("span", "chip locked", "locked"));
    const age = el("span", null, memory.age || "");
    if (memory.created_at_ms) age.title = new Date(memory.created_at_ms).toLocaleString();
    meta.appendChild(age);
    meta.appendChild(el("span", "id", memory.memory_id));
    meta.appendChild(el("span", "spacer"));

    const actions = el("span", "actions");
    const forget = el("button", null, "Forget");
    if (memory.locked) {
      forget.disabled = true;
      forget.title = "Locked memories are protected. Unlock it from an agent first.";
    }
    forget.addEventListener("click", () => {
      actions.replaceChildren();
      const confirm = el("button", "danger", "Forget for every agent");
      const cancel = el("button", null, "Cancel");
      cancel.addEventListener("click", () => actions.replaceChildren(forget));
      confirm.addEventListener("click", async () => {
        confirm.disabled = true; cancel.disabled = true;
        try {
          await api("/viewer/api/forget", { memory_id: memory.memory_id });
          card.remove();
          state.total = Math.max(0, state.total - 1);
          state.offset = Math.max(0, state.offset - 1);
          updateSummary();
          showError("");
        } catch (error) {
          showError("Could not forget " + memory.memory_id + ": " + error.message);
          actions.replaceChildren(forget);
        }
      });
      actions.append(confirm, cancel);
    });
    actions.appendChild(forget);
    meta.appendChild(actions);

    card.appendChild(meta);
    const text = el("div", "text", memory.text + (memory.text_truncated ? " …" : ""));
    card.appendChild(text);
    if (memory.files && memory.files.length) {
      const files = el("div", "files");
      for (const file of memory.files) files.appendChild(el("span", "chip id", file));
      card.appendChild(files);
    }
    return card;
  }

  function updateSummary() {
    const shown = $("list").children.length;
    $("summary").textContent = state.total === 1 ? "1 memory" : state.total + " memories";
    $("more").hidden = shown >= state.total;
    if (state.total === 0) {
      $("list").replaceChildren(el("div", "notice", "No memories match."));
      $("more").hidden = true;
    }
  }

  async function load(reset) {
    if (reset) state.offset = 0;
    const seq = ++state.seq;
    state.loading = true;
    $("more").disabled = true;
    try {
      const data = await api("/viewer/api/memories", filters());
      if (seq !== state.seq) return;
      showError("");
      $("token-box").hidden = true;
      if (reset) $("list").replaceChildren();
      const facets = data.facets || {};
      fillSelect($("project"), facets.projects);
      fillSelect($("type"), facets.memory_types);
      fillSelect($("host"), facets.hosts);
      for (const memory of data.memories || []) $("list").appendChild(renderCard(memory));
      state.total = data.total || 0;
      state.offset += (data.memories || []).length;
      updateSummary();
    } catch (error) {
      if (seq === state.seq) showError(error.message);
    } finally {
      if (seq === state.seq) { state.loading = false; $("more").disabled = false; }
    }
  }

  let debounce;
  $("query").addEventListener("input", () => {
    clearTimeout(debounce);
    debounce = setTimeout(() => load(true), 200);
  });
  for (const id of ["project", "type", "host"]) $(id).addEventListener("change", () => load(true));
  $("more").addEventListener("click", () => load(false));
  $("token-save").addEventListener("click", () => {
    token = $("token").value.trim();
    sessionStorage.setItem("wax-viewer-token", token);
    load(true);
  });
  load(true);
})();
</script>
</body>
</html>
"""#
}
#endif

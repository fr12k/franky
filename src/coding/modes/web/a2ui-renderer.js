"use strict";

// Shared component catalog and bindings. Each page supplies its own state and action handler.
window.createA2uiRenderer = function (state, fireAction, options = {}) {
  // A replaced component may still have a queued click event. Only buttons
  // from the latest component snapshot are allowed to submit actions.
  let generation = 0;
  const renderedPaths = new Map();
  const liveBindings = [];
  // Keep the legacy slash-as-root read alias for existing surfaces.
  function tokens(path) {
    if (typeof path !== "string" || !path.startsWith("/") || /~(?![01])/.test(path)) return null;
    const parts = path.slice(1).split("/").map(s => s.replace(/~1/g, "/").replace(/~0/g, "~"));
    if (parts.some(key => key === "__proto__" || key === "prototype" || key === "constructor")) return null;
    return parts;
  }
  function isObject(value) {
    return value !== null && typeof value === "object";
  }
  if (!isObject(state.localModel) || Array.isArray(state.localModel)) state.localModel = {};
  function put(obj, key, value) {
    Object.defineProperty(obj, key, { value, writable: true, enumerable: true, configurable: true });
  }
  function validKey(obj, key) {
    return !Array.isArray(obj) || (/^(0|[1-9][0-9]*)$/.test(key) && Number(key) < obj.length);
  }
  function pointerGet(obj, path) {
    if (path === "" || path === "/") return obj;
    const segs = tokens(path);
    if (!segs) return undefined;
    for (const key of segs) {
      if (!isObject(obj) || !validKey(obj, key) || !Object.hasOwn(obj, key)) return undefined;
      obj = obj[key];
    }
    return obj;
  }
  function pointerSet(obj, path, value) {
    const segs = tokens(path);
    if (!segs || segs.length === 0 || path === "/" || !isObject(obj) ||
        segs.some(key => key === "__proto__" || key === "prototype" || key === "constructor")) return false;
    // Check the complete traversal before creating intermediate objects, so
    // a rejected array index cannot leave a partially-mutated model behind.
    let current = obj;
    for (let i = 0; i < segs.length - 1; i++) {
      const key = segs[i];
      if (!validKey(current, key)) return false;
      if (!Object.hasOwn(current, key) || !isObject(current[key])) {
        current = null;
        break;
      }
      current = current[key];
    }
    if (current !== null && !validKey(current, segs[segs.length - 1])) return false;
    current = obj;
    for (let i = 0; i < segs.length; i++) {
      const key = segs[i];
      if (!validKey(current, key)) return false;
      if (i === segs.length - 1) put(current, key, value);
      else {
        if (!Object.hasOwn(current, key) || !isObject(current[key])) put(current, key, {});
        current = current[key];
      }
    }
    return true;
  }
  function canSetPointer(obj, path) {
    const segs = tokens(path);
    if (!segs || segs.length === 0 || path === "/" || !isObject(obj) ||
        segs.some(key => key === "__proto__" || key === "prototype" || key === "constructor")) return false;
    let current = obj;
    for (let i = 0; i < segs.length; i++) {
      const key = segs[i];
      if (!validKey(current, key)) return false;
      if (i === segs.length - 1) return true;
      if (!Object.hasOwn(current, key) || !isObject(current[key])) return true;
      current = current[key];
    }
    return false;
  }
  function deepMerge(dst, src) {
    for (const [key, value] of Object.entries(src || {})) {
      if (key === "__proto__" || key === "prototype" || key === "constructor") continue;
      const previous = Object.hasOwn(dst, key) ? dst[key] : undefined;
      if (isObject(value) && !Array.isArray(value) && isObject(previous) && !Array.isArray(previous)) {
        deepMerge(previous, value);
      } else {
        put(dst, key, value);
      }
    }
    return dst;
  }

  function getBinding(value) {
    if (!isObject(value) || Array.isArray(value)) return null;
    const keys = Object.keys(value);
    if (keys.length !== 1 || (keys[0] !== "@path" && keys[0] !== "@local")) return null;
    const path = value[keys[0]];
    if (typeof path !== "string" || path.length < 2 || path.length > 512) return null;
    if (keys[0] === "@local") {
      const localPath = "/" + path.replace(/^\/+/, "");
      if (localPath === "/" || !localPath.startsWith("/local/") || !tokens(localPath)) return null;
      return { source: keys[0], path: localPath };
    }
    if (!tokens(path)) return null;
    return { source: keys[0], path };
  }

  function readSourceValue(source, path) {
    if (source === "@path") return pointerGet(state.dataModel, path);
    if (source === "@local") return pointerGet(state.localModel, path);
    return undefined;
  }
  function resolveDynamic(v, read = readSourceValue) {
    if (v == null) return "";
    if (typeof v === "string") return v;
    if (typeof v === "object") {
      const keys = Object.keys(v);
      if (keys.length === 1 && (keys[0] === "@path" || keys[0] === "@local") && typeof v[keys[0]] === "string") {
        const binding = getBinding(v);
        if (!binding) return "";
        const r = read(binding.source, binding.path);
        if (r == null) return "";
        return typeof r === "object" ? JSON.stringify(r) : String(r);
      }
    }
    return String(v);
  }
  function resolveVisible(value) {
    if (typeof value === "boolean") return value;
    const binding = getBinding(value);
    if (!binding) return true;
    const resolved = readSourceValue(binding.source, binding.path);
    return resolved === true;
  }

  function readRenderedValue(source, path) {
    const key = source + path;
    if (!renderedPaths.has(key)) {
      const parts = path === "" || path === "/" ? [] : tokens(path);
      if (parts) renderedPaths.set(key, { source, parts });
    }
    return readSourceValue(source, path);
  }
  const renderDynamic = v => resolveDynamic(v, readRenderedValue);

  // Resolve an action context: {"k": {"@path": "/..."}} → {"k": value}
  function resolveContext(ctx) {
    const out = Object.create(null);
    for (const [k, v] of Object.entries(ctx || {})) {
      const binding = getBinding(v);
      // Local model reads are intentionally excluded from agent actions; callers
      // must pass a literal if they explicitly intend to submit a value.
      out[k] = binding && binding.source === "@path" ? readSourceValue(binding.source, binding.path) : v;
    }
    return out;
  }

  let surfaceRoot = null;
  function applyLocalAction(action) {
    if (!isObject(action) || Array.isArray(action)) return false;
    const operation = action.operation;
    const path = action.path;
    const parts = typeof path === "string" && path.length <= 512 ? tokens(path) : null;
    if (!parts || parts.length < 2 || parts[0] !== "local" || !isObject(state.localModel)) return false;
    const localPath = "/local/" + parts.slice(1).map(part => part.replace(/~/g, "~0").replace(/\//g, "~1")).join("/");
    if (operation === "setPath") {
      if (Object.keys(action).some(key => !["operation", "path", "value"].includes(key)) ||
          Object.keys(action).length !== 3) return false;
      const value = action.value;
      if (value === null || typeof value === "string" || typeof value === "boolean" ||
          (typeof value === "number" && Number.isFinite(value) && Math.abs(value) <= 1000000)) {
        pointerSet(state.localModel, localPath, value);
        return true;
      }
      return false;
    }
    if (operation === "increment") {
      const current = pointerGet(state.localModel, localPath);
      const delta = action.delta === undefined ? 1 : action.delta;
      const min = action.min === undefined ? (action.max === undefined ? -1000000 : action.max) : action.min;
      const max = action.max === undefined ? (action.min === undefined ? 1000000 : action.min) : action.max;
      if ((action.min === undefined && action.max === undefined) ||
          Object.keys(action).some(key => !["operation", "path", "delta", "min", "max"].includes(key)) ||
          !Number.isSafeInteger(current) || Math.abs(current) > 1000000 ||
          !Number.isSafeInteger(delta) || Math.abs(delta) > 1000 ||
          !Number.isSafeInteger(min) || !Number.isSafeInteger(max) || min > max ||
          min < -1000000 || max > 1000000) return false;
      const next = Math.max(min, Math.min(max, current + delta));
      if (!Number.isSafeInteger(next) || Math.abs(next) > 1000000) return false;
      if (next === current) return false;
      pointerSet(state.localModel, localPath, next);
      return true;
    }
    return false;
  }

  // ── component renderers ───────────────────────────────────────────
  function boundedChildren(def) {
    return (def.children || []).slice(0, 512);
  }

  // Bound displayed text by UTF-8 bytes without splitting a surrogate pair.
  function boundedText(value, maxBytes) {
    let text = "";
    let bytes = 0;
    for (const ch of value) {
      const cp = ch.codePointAt(0);
      const size = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
      if (bytes + size > maxBytes) break;
      text += ch;
      bytes += size;
    }
    return text;
  }

  const tableText = value => boundedText(value, 512);
  const nonblankText = value => /[^ \t\r\n]/.test(value);
  const validTableName = value => typeof value === "string" && nonblankText(value) &&
    value.length <= 512 && tableText(value) === value;

  const badgeTones = new Set(["neutral", "info", "success", "warning", "error"]);
  const badgeText = value => typeof value === "string" && value.length <= 128 &&
    nonblankText(value) && boundedText(value, 128) === value ? value : "—";

  const alertTones = new Set(["info", "success", "warning", "error"]);
  const alertText = value => typeof value === "string" && value.length <= 512 &&
    nonblankText(value) ? value : "";

  const renderers = {
    Column(def, render) {
      const el = document.createElement("div");
      el.className = "a2-column a2-card";
      for (const kid of boundedChildren(def)) render(kid, el);
      return el;
    },
    Row(def, render) {
      const el = document.createElement("div");
      el.className = "a2-row";
      for (const kid of boundedChildren(def)) render(kid, el);
      return el;
    },
    Text(def) {
      const el = document.createElement("p");
      el.className = "a2-text";
      el.textContent = renderDynamic(def.text);
      return el;
    },
    Badge(def) {
      const el = document.createElement("span");
      const tone = badgeTones.has(def.tone) ? def.tone : "neutral";
      el.className = "a2-badge a2-badge-" + tone;
      const binding = getBinding(def.label);
      if (binding) {
        el.setAttribute("role", "status");
        const refresh = () => {
          const text = badgeText(readSourceValue(binding.source, binding.path));
          if (el.textContent !== text) el.textContent = text;
        };
        refresh();
        liveBindings.push({ source: binding.source, refresh });
      } else {
        el.textContent = badgeText(def.label);
      }
      return el;
    },
    Progress(def) {
      const wrap = document.createElement("div");
      wrap.className = "a2-progress";
      const label = badgeText(def.label);
      const text = document.createElement("span");
      text.className = "a2-progress-label";
      text.textContent = label;
      const bar = document.createElement("progress");
      bar.setAttribute("aria-label", label);
      bar.setAttribute("max", "100");
      const display = document.createElement("span");
      display.className = "a2-progress-value";
      const refresh = value => {
        if (typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 100) {
          bar.setAttribute("value", String(value));
          display.textContent = `${value}%`;
        } else {
          bar.removeAttribute("value");
          display.textContent = "In progress";
        }
      };
      const binding = getBinding(def.value);
      if (binding) {
        const update = () => refresh(readSourceValue(binding.source, binding.path));
        update();
        liveBindings.push({ source: binding.source, refresh: update });
      } else {
        refresh(def.value);
      }
      wrap.append(text, bar, display);
      return wrap;
    },
    Alert(def) {
      const el = document.createElement("div");
      const tone = alertTones.has(def.tone) ? def.tone : "info";
      el.className = "a2-alert a2-alert-" + tone;
      el.setAttribute("role", tone === "error" ? "alert" : "status");
      const binding = getBinding(def.text);
      if (binding) {
        const refresh = () => {
          const text = alertText(readSourceValue(binding.source, binding.path));
          if (el.textContent !== text) el.textContent = text;
        };
        refresh();
        liveBindings.push({ source: binding.source, refresh });
      } else {
        el.textContent = alertText(def.text);
      }
      return el;
    },
    DataTable(def, render, budget) {
      const captionText = typeof def.caption === "string" ? tableText(def.caption) : "";
      const caption = nonblankText(captionText) ? captionText : "";
      const emptyText = typeof def.emptyText === "string" ? tableText(def.emptyText) : "No results";
      const empty = (message) => {
        const wrap = document.createElement("div");
        wrap.className = "a2-datatable-empty";
        if (caption) {
          const title = document.createElement("p");
          title.className = "a2-datatable-empty-caption";
          title.textContent = caption;
          wrap.appendChild(title);
        }
        const text = document.createElement("p");
        text.textContent = message;
        wrap.appendChild(text);
        return wrap;
      };
      const binding = def.rows;
      const columns = def.columns;
      if (!caption || !binding || typeof binding !== "object" || Array.isArray(binding) ||
          !getBinding(binding) || !Array.isArray(columns) ||
          columns.length < 1 || columns.length > 12 ||
          !Array.from(columns).every(col => col && typeof col === "object" && !Array.isArray(col) &&
            validTableName(col.key) && validTableName(col.label) &&
            (col.align === undefined || ["start", "center", "end"].includes(col.align))) ||
          new Set(columns.map(col => col.key)).size !== columns.length) {
        return empty(emptyText);
      }
      const rowsBinding = getBinding(binding);
      const rows = readSourceValue(rowsBinding.source, rowsBinding.path);
      if (!Array.isArray(rows) || !rows.length) return empty(emptyText);

      // Count headers as well as data cells, across attached and detached trees.
      const count = Math.min(rows.length, 100, Math.floor(budget.cells / columns.length) - 1);
      if (count < Math.min(rows.length, 100) || rows.length > 100) budget.limited = true;
      if (count <= 0) return empty("Results omitted because rendering limits were reached.");
      budget.cells -= (count + 1) * columns.length;

      const wrap = document.createElement("div");
      wrap.className = "a2-datatable-scroll";
      wrap.setAttribute("role", "region");
      wrap.setAttribute("aria-label", caption);
      wrap.setAttribute("tabindex", "0");
      const table = document.createElement("table");
      table.className = "a2-datatable";
      const title = document.createElement("caption");
      title.textContent = caption;
      const head = document.createElement("thead");
      const headerRow = document.createElement("tr");
      for (const col of columns) {
        const th = document.createElement("th");
        th.setAttribute("scope", "col");
        th.className = "a2-datatable-align-" + (col.align || "start");
        th.textContent = tableText(col.label);
        headerRow.appendChild(th);
      }
      head.appendChild(headerRow);
      const body = document.createElement("tbody");
      for (let i = 0; i < count; i++) {
        const tr = document.createElement("tr");
        const row = rows[i];
        for (const col of columns) {
          const td = document.createElement("td");
          td.className = "a2-datatable-align-" + (col.align || "start");
          const value = row && typeof row === "object" && !Array.isArray(row) && Object.hasOwn(row, col.key)
            ? row[col.key] : undefined;
          td.textContent = typeof value === "string" ? tableText(value)
            : typeof value === "boolean" || (typeof value === "number" && Number.isFinite(value))
              ? String(value) : "—";
          tr.appendChild(td);
        }
        body.appendChild(tr);
      }
      table.append(title, head, body);
      wrap.appendChild(table);
      return wrap;
    },
    Button(def) {
      const el = document.createElement("button");
      el.className = "a2-button";
      el.textContent = renderDynamic(def.label);
      const renderedGeneration = generation;
      const eventAction = def.action && def.action.event;
      const localAction = def.action && def.action.local;
      el.addEventListener("click", () => {
        if (renderedGeneration !== generation) return;
        if (localAction) {
          if (surfaceRoot && applyLocalAction(localAction)) {
            if (typeof options.onLocalChange === "function") options.onLocalChange({ action: localAction, state });
            else renderTree(surfaceRoot);
          }
          return;
        }
        if (eventAction) fireAction(def);
      });
      return el;
    },
    TextField(def) {
      const wrap = document.createElement("div");
      wrap.className = "a2-field";
      const label = document.createElement("label");
      const input = document.createElement("input");
      input.type = "text";
      input.id = "a2tf-" + def.id;
      input.name = input.id;
      label.htmlFor = input.id;
      const labelText = renderDynamic(def.label);
      label.textContent = labelText;
      if (!labelText) input.setAttribute("aria-label", def.id);
      const binding = getBinding(def.value);
      if (binding) {
        const cur = readSourceValue(binding.source, binding.path);
        input.value = cur == null ? "" : String(cur);
        // Inputs bound to server state retain their established renderer-local edit semantics;
        // local-source bindings write only to client-only state.
        input.addEventListener("input", () => {
          const model = binding.source === "@local" ? state.localModel : state.dataModel;
          if (!canSetPointer(model, binding.path)) return;
          pointerSet(model, binding.path, input.value);
        });
      }
      wrap.append(label, input);
      return wrap;
    },
    CheckBox(def) {
      const wrap = document.createElement("div");
      wrap.className = "a2-check";
      const input = document.createElement("input");
      input.type = "checkbox";
      input.id = "a2cb-" + def.id;
      input.name = input.id;
      const label = document.createElement("label");
      label.htmlFor = input.id;
      const labelText = renderDynamic(def.label);
      label.textContent = labelText;
      if (!labelText) input.setAttribute("aria-label", def.id);
      const binding = getBinding(def.checked);
      if (binding) {
        const cur = readSourceValue(binding.source, binding.path);
        input.checked = cur === true;
        input.addEventListener("change", () => {
          const model = binding.source === "@local" ? state.localModel : state.dataModel;
          if (!canSetPointer(model, binding.path)) return;
          pointerSet(model, binding.path, input.checked);
        });
      } else {
        input.checked = def.checked === true;
      }
      wrap.append(input, label);
      return wrap;
    },
    Card(def, render) {
      const el = document.createElement("div");
      el.className = "a2-card-box" + (def.role === "slide" ? " a2-slide" : "");
      if (def.title != null) {
        const t = document.createElement("p");
        t.className = "a2-card-title";
        t.textContent = renderDynamic(def.title);
        el.appendChild(t);
      }
      if (def.subtitle != null) {
        const s = document.createElement("p");
        s.className = "a2-card-sub";
        s.textContent = renderDynamic(def.subtitle);
        el.appendChild(s);
      }
      for (const kid of boundedChildren(def)) render(kid, el);
      return el;
    },
    // Plan 4.7 franky catalog: tool invocation card.
    ToolCall(def) {
      const el = document.createElement("div");
      const status = typeof def.status === "string" ? def.status : "done";
      el.className = "a2-toolcall a2-toolcall-" + status;
      const head = document.createElement("div");
      head.className = "a2-toolcall-head";
      const badge = document.createElement("span");
      badge.className = "a2-toolcall-badge";
      badge.textContent = status === "running" ? "running" : status === "error" ? "error" : "done";
      const name = document.createElement("span");
      name.className = "a2-toolcall-name";
      name.textContent = renderDynamic(def.name);
      head.append(badge, name);
      el.appendChild(head);
      if (def.args != null) {
        const args = document.createElement("pre");
        args.className = "a2-code a2-toolcall-args";
        args.textContent = renderDynamic(def.args);
        el.appendChild(args);
      }
      if (def.result != null) {
        const result = document.createElement("pre");
        result.className = "a2-code a2-toolcall-result";
        result.textContent = renderDynamic(def.result);
        el.appendChild(result);
      }
      return el;
    },
    // Plan 4.7 franky catalog: monospace code block.
    CodeBlock(def) {
      const el = document.createElement("pre");
      el.className = "a2-code";
      if (def.lang != null) el.dataset.lang = renderDynamic(def.lang);
      el.textContent = renderDynamic(def.code);
      return el;
    },
    // Plan 4.7 franky catalog: unified-diff view.
    Diff(def) {
      const wrap = document.createElement("div");
      wrap.className = "a2-diff";
      if (def.path != null) {
        const p = document.createElement("div");
        p.className = "a2-diff-path";
        p.textContent = renderDynamic(def.path);
        wrap.appendChild(p);
      }
      const table = document.createElement("table");
      table.className = "a2-diff-table";
      const tbody = document.createElement("tbody");
      for (const line of renderDynamic(def.diff).split("\n")) {
        if (line.startsWith("--- ") || line.startsWith("+++ ")) continue;
        const tr = document.createElement("tr");
        const td = document.createElement("td");
        if (line.startsWith("@@")) {
          tr.className = "a2-diff-info";
          td.textContent = line;
        } else if (line.startsWith("+")) {
          tr.className = "a2-diff-ins";
          td.textContent = line;
        } else if (line.startsWith("-")) {
          tr.className = "a2-diff-del";
          td.textContent = line;
        } else {
          tr.className = "a2-diff-ctx";
          td.textContent = line;
        }
        tr.appendChild(td);
        tbody.appendChild(tr);
      }
      table.appendChild(tbody);
      wrap.appendChild(table);
      return wrap;
    },
    // Plan 7.2: text bound to a data path, grown by appendDataModel
    // deltas (append semantics).
    StreamingText(def) {
      const el = document.createElement("p");
      el.className = "a2-text a2-streaming";
      el.textContent = renderDynamic({ "@path": def.path });
      return el;
    },
    // Plan 4.7 franky catalog: collapsible reasoning block.
    ThinkingBlock(def) {
      const det = document.createElement("details");
      det.className = "a2-thinking";
      det.open = def.collapsed === false;
      const sum = document.createElement("summary");
      sum.textContent = "Thinking";
      const body = document.createElement("div");
      body.className = "a2-thinking-body";
      body.textContent = renderDynamic(def.text);
      det.append(sum, body);
      return det;
    },
  };
  function renderTree(surfaceEl) {
    surfaceRoot = surfaceEl;
    generation++;
    renderedPaths.clear();
    liveBindings.length = 0;
    if (typeof surfaceEl.replaceChildren === "function") surfaceEl.replaceChildren();
    else if (Array.isArray(surfaceEl.children)) surfaceEl.children.length = 0;
    else surfaceEl.textContent = "";
    const components = state.components.slice(0, 512);
    const byId = new Map(components.map(c => [c.id, c]));
    const active = new Set();
    let remaining = 2048;
    let limited = components.length < state.components.length;
    const tableBudget = { cells: 5000, limited: false };
    const renderInto = (id, parent) => {
      const def = byId.get(id);
      if (!def) return; // dangling reference (id not in this surface)
      if (remaining === 0 || active.size >= 32 || active.has(id)) {
        limited = true;
        return;
      }
      remaining--;
      if (!resolveVisible(def.visible)) return;
      if (def.children?.length > 512) limited = true;
      if (!Object.hasOwn(renderers, def.component)) {
        const w = document.createElement("div");
        w.className = "a2-text";
        w.textContent = `[unsupported component: ${def.component}]`;
        parent.appendChild(w);
        return;
      }
      active.add(id);
      parent.appendChild(renderers[def.component](def, renderInto, tableBudget));
      active.delete(id);
    };
    const attached = new Set();
    // Iterative reachability keeps detached host components separate
    // without recursing through an untrusted snapshot.
    const markAttached = id => {
      const pending = [id];
      while (pending.length) {
        const next = pending.pop();
        if (attached.has(next)) continue;
        attached.add(next);
        const def = byId.get(next);
        if (!def) continue;
        for (const k of boundedChildren(def)) pending.push(k);
        if (def.child) pending.push(def.child);
      }
    };
    if (byId.has("root")) {
      markAttached("root");
      renderInto("root", surfaceEl);
    }
    // Render detached trees from their roots, not every component in them.
    // A detached permission card, for example, already renders its buttons.
    const referenced = new Set();
    for (const c of components) {
      if (attached.has(c.id)) continue;
      for (const id of boundedChildren(c)) referenced.add(id);
      if (c.child) referenced.add(c.child);
    }
    // Detached host components get their own budget so a large model tree
    // cannot consume the budget needed to display permission controls.
    remaining = 2048;
    for (const c of components) {
      if (!attached.has(c.id) && !referenced.has(c.id)) {
        markAttached(c.id);
        renderInto(c.id, surfaceEl);
      }
    }
    // A malformed cyclic snapshot has no graph root. Keep the renderer's
    // existing cycle guard and render any remaining disconnected group once.
    for (const c of components) {
      if (!attached.has(c.id)) {
        markAttached(c.id);
        renderInto(c.id, surfaceEl);
      }
    }
    if (limited || tableBudget.limited) {
      const notice = document.createElement("p");
      notice.className = "a2-text";
      notice.textContent = "Some UI was omitted because it exceeded rendering limits.";
      surfaceEl.appendChild(notice);
    }
  }

  const isRecord = value => isObject(value) && !Array.isArray(value);

  // A merge touches a binding if it writes that path, replaces an ancestor,
  // or merges into the bound object itself. Sibling changes don't count.
  function mergeTouches(model, patch, parts) {
    for (const key of parts) {
      if (!Object.hasOwn(patch, key)) return false;
      patch = patch[key];
      model = isObject(model) && Object.hasOwn(model, key) ? model[key] : undefined;
      if (!isRecord(patch) || !isRecord(model)) return true;
    }
    return true;
  }

  // Keep the existing render path for general binding changes. When only
  // live components depend on the update, patch them without detaching controls.
  function applyDataChange(touches, mutate) {
    const inPlace = liveBindings.length > 0 &&
      !Array.from(renderedPaths.values()).some(binding => binding.source === "@path" && touches(binding.parts));
    mutate();
    if (inPlace) for (const binding of liveBindings) binding.refresh();
    return inPlace;
  }

  function updateDataModel(data) {
    const patch = data || {};
    return applyDataChange(parts => mergeTouches(state.dataModel, patch, parts), () => {
      if (!isObject(state.dataModel)) state.dataModel = {};
      deepMerge(state.dataModel, patch);
    });
  }

  function updateLocalModel(data) {
    const patch = data || {};
    const localPatch = isObject(patch.local) && !Array.isArray(patch.local) ? patch.local : patch;
    deepMerge(state.localModel, { local: localPatch });
    return false;
  }

  function appendLocalModel(path, delta) {
    if (!isObject(state.localModel) || typeof path !== "string" || !path.startsWith("/local/") || !tokens(path)) return false;
    const cur = pointerGet(state.localModel, path);
    pointerSet(state.localModel, path, (cur == null ? "" : String(cur)) + delta);
    return false;
  }

  function appendDataModel(path, delta) {
    const appended = path === "/" ? null : tokens(path);
    return applyDataChange(parts => !appended ||
      (parts.length <= appended.length ? parts.every((key, i) => key === appended[i]) :
        appended.every((key, i) => key === parts[i])), () => {
      if (!isObject(state.dataModel)) state.dataModel = {};
      const cur = pointerGet(state.dataModel, path);
      pointerSet(state.dataModel, path, (cur == null ? "" : String(cur)) + delta);
    });
  }

  return { pointerGet, pointerSet, resolveDynamic, resolveContext, renderTree, deepMerge, updateDataModel, updateLocalModel, appendDataModel, appendLocalModel };
};

// Export the production factory for CommonJS-based renderer tests. Browser hosts
// continue to use the global above and require no module loader.
if (typeof module !== "undefined" && module.exports) module.exports = window.createA2uiRenderer;

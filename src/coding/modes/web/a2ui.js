"use strict";
// ── A2UI surface renderer (main chat window integration) ─────────
// Uses the same component renderer as /a2ui.html, namespaced under
// window.A2UI so it can coexist with app.js. Consumes /a2ui/events
// (A2UI v1.0 envelopes over SSE), renders the catalog subset
// (Column, Row, Text, Button, TextField, CheckBox, Card) into
// #a2ui-surface, and POSTs Button actions to /a2ui/action. Data
// bindings are renderer-local per spec ({"@path": "/json/pointer"}
// against the surface data model, RFC 6901); state reaches the agent
// only via Button actions.
//
// Only loaded when the proxy was started with --a2ui; app.js calls
// A2UI.init({ onSurfaceUpdate }) once.

window.A2UI = (function () {
    const state = { components: [], dataModel: null, version: 0 };
    let surfaceEl = null;
    let onUpdate = null;

    const { resolveDynamic, resolveContext, renderTree, updateDataModel, appendDataModel } = window.createA2uiRenderer(state, fireAction, {
        onLocalChange: () => {
            render();
            if (onUpdate) onUpdate();
        },
    });

    // v3.x -- sandboxRpc interceptor. The vendored renderer's
    // evaluateFunctionCall only knows Basic Catalog functions; sandboxRpc
    // is a franky extension that POSTs to /a2ui/rpc (LLM-free backend
    // call). We intercept button clicks in the capture phase so the
    // renderer's own handler never sees sandboxRpc (it would no-op).
    function findComponentById(id) {
        for (const c of state.components) if (c.id === id) return c;
        return null;
    }

    function handleSandboxRpc(def) {
        const fc = def.action && def.action.functionCall;
        if (!fc || fc["@call"] !== "sandboxRpc") return false;
        const args = fc.args || {};
        // Resolve @path/@local refs in arguments before POSTing.
        const resolved = {};
        for (const [k, v] of Object.entries(args)) {
            resolved[k] = resolveDynamic(v);
        }
        fetch("/a2ui/rpc", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(resolved),
        }).catch((e) => console.error("sandboxRpc POST failed", e));
        return true;
    }

    function onSurfaceClick(e) {
        const btn = e.target.closest("button");
        if (!btn || !btn.dataset.componentId) return;
        const def = findComponentById(btn.dataset.componentId);
        if (!def) return;
        if (handleSandboxRpc(def)) {
            e.preventDefault();
            e.stopPropagation();
        }
    }

    function render() {
        if (!surfaceEl) return;
        surfaceEl.textContent = "";
        // Invalidate detached buttons even when the new surface is empty.
        renderTree(surfaceEl);
        syncSlides();
        if (!state.components.length) {
            const d = document.createElement("div");
            d.className = "a2-empty";
            d.textContent = "No UI yet — ask the agent to render something (e.g. “show me a form”).";
            surfaceEl.appendChild(d);
            return;
        }
    }

    function syncSlides() {
        if (window.syncA2uiSlides) window.syncA2uiSlides(surfaceEl, state);
    }

    // ── actions → agent ───────────────────────────────────────────
    async function fireAction(def) {
        const ev = (def.action && def.action.event) || {};
        const payload = {
            version: "1.0",
            action: {
                name: ev.name || "unknown",
                surfaceId: "main",
                sourceComponentId: def.id,
                timestamp: new Date().toISOString(),
                userMessage: resolveDynamic(ev.userMessage) || undefined,
                context: resolveContext(ev.context),
            },
        };
        try {
            await fetch("/a2ui/action", {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify(payload),
            });
        } catch (e) {
            console.error("A2UI action POST failed", e);
        }
    }

    // ── envelopes ─────────────────────────────────────────────────
    function applyEnvelope(env) {
        const payload = env.updateComponents || env.updateDataModel || env.appendDataModel || env.deleteSurface || env.createSurface;
        if (payload && payload.surfaceId && payload.surfaceId !== "main") return;
        if (env.createSurface) return; // surface is implicit
        if (env.updateComponents) {
            // Server broadcasts the complete current component list, including projections.
            state.components = env.updateComponents.components || [];
            render();
            if (onUpdate) onUpdate();
            return;
        }
        if (env.updateDataModel) {
            if (!updateDataModel(env.updateDataModel.data)) render();
            if (onUpdate) onUpdate();
            return;
        }
        if (env.appendDataModel) {
            // Plan 7.2: append delta to the string at path (O(delta)).
            const a = env.appendDataModel;
            if (typeof a.path === "string" && typeof a.delta === "string") {
                if (!appendDataModel(a.path, a.delta)) render();
                if (onUpdate) onUpdate();
            }
            return;
        }
        if (env.deleteSurface) {
            state.components = [];
            state.dataModel = null;
            render();
        }
    }

    function connect() {
        const es = new EventSource("/a2ui/events");
        es.addEventListener("a2ui_snapshot", (e) => {
            const snap = JSON.parse(e.data);
            state.components = snap.components || [];
            state.dataModel = snap.dataModel;
            state.version = snap.version || 0;
            render();
        });
        for (const kind of ["a2ui_updateComponents", "a2ui_updateDataModel", "a2ui_appendDataModel", "a2ui_deleteSurface", "a2ui_createSurface"]) {
            es.addEventListener(kind, (e) => applyEnvelope(JSON.parse(e.data)));
        }
        // EventSource auto-reconnects and resends Last-Event-ID; the
        // server answers a stale id with a fresh snapshot.
    }

    function init(opts) {
        surfaceEl = document.getElementById("a2ui-surface");
        onUpdate = (opts && opts.onSurfaceUpdate) || null;
        // v3.x -- capture-phase click interceptor for sandboxRpc buttons.
        surfaceEl.addEventListener("click", onSurfaceClick, true);
        render();
        connect();
    }

    return { init };
})();

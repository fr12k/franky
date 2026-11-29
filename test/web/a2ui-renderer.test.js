"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");

class Element {
  constructor(tag) {
    this.tagName = tag;
    this.children = [];
    this.attributes = Object.create(null);
    this.className = "";
    this.textContent = "";
    this.dataset = Object.create(null);
    this.value = "";
    this.checked = false;
    this.listeners = Object.create(null);
    this.classList = { add: name => { this.className += `${this.className ? " " : ""}${name}`; } };
  }
  append(...nodes) { for (const node of nodes) this.appendChild(node); }
  appendChild(node) { this.children.push(node); return node; }
  set textContent(value) { this._textContent = String(value); this.children = []; }
  get textContent() { return this._textContent || ""; }
  setAttribute(key, value) { this.attributes[key] = String(value); }
  removeAttribute(key) { delete this.attributes[key]; }
  addEventListener(name, callback) { this.listeners[name] = callback; }
  input() { this.listeners.input?.(); }
  change() { this.listeners.change?.(); }
  click() { this.listeners.click?.(); }
}

global.window = {};
const createRenderer = require("../../src/coding/modes/web/a2ui-renderer.js");
global.document = { createElement: tag => new Element(tag) };

function setup(components, dataModel = {}, fireAction = () => {}) {
  const state = { components, dataModel, localModel: {} };
  const root = new Element("main");
  const renderer = createRenderer(state, fireAction);
  renderer.renderTree(root);
  return { state, root, renderer };
}

test("bound Badge updates in place without detaching the rendered element", () => {
  const { root, renderer, state } = setup([
    { id: "root", component: "Column", children: ["badge"] },
    { id: "badge", component: "Badge", label: { "@path": "/status" }, tone: "success" },
  ], { status: "Ready" });
  const badge = root.children[0].children[0];
  assert.equal(badge.textContent, "Ready");
  assert.equal(badge.attributes.role, "status");
  assert.equal(renderer.updateDataModel({ status: "Complete" }), true);
  assert.equal(state.dataModel.status, "Complete");
  assert.equal(root.children[0].children[0], badge);
  assert.equal(badge.textContent, "Complete");
});

test("bound Alert renders text and tone with appropriate ARIA role", () => {
  const { root, renderer } = setup([
    { id: "root", component: "Column", children: ["err", "info"] },
    { id: "err", component: "Alert", text: { "@path": "/msg" }, tone: "error" },
    { id: "info", component: "Alert", text: "Build succeeded", tone: "info" },
  ], { msg: "Build failed" });
  const errAlert = root.children[0].children[0];
  const infoAlert = root.children[0].children[1];
  assert.equal(errAlert.textContent, "Build failed");
  assert.equal(errAlert.attributes.role, "alert");
  assert.equal(errAlert.className, "a2-alert a2-alert-error");
  assert.equal(infoAlert.textContent, "Build succeeded");
  assert.equal(infoAlert.attributes.role, "status");
  assert.equal(infoAlert.className, "a2-alert a2-alert-info");
  // Bound text updates in place.
  assert.equal(renderer.updateDataModel({ msg: "Tests failed" }), true);
  assert.equal(errAlert.textContent, "Tests failed");
});

test("bound Progress handles valid, indeterminate, and out-of-range values in place", () => {
  const { root, renderer } = setup([
    { id: "progress", component: "Progress", label: "Build", value: { "@path": "/percent" } },
  ], { percent: 45 });
  const wrap = root.children[0];
  const bar = wrap.children[1];
  const text = wrap.children[2];
  assert.equal(bar.attributes.value, "45");
  assert.equal(renderer.updateDataModel({ percent: 100 }), true);
  assert.equal(bar.attributes.value, "100");
  assert.equal(text.textContent, "100%");
  assert.equal(renderer.updateDataModel({ percent: null }), true);
  assert.equal(Object.hasOwn(bar.attributes, "value"), false);
  assert.equal(text.textContent, "In progress");
  renderer.updateDataModel({ percent: 140 });
  assert.equal(Object.hasOwn(bar.attributes, "value"), false);
});

test("multiple bound live components update together in place", () => {
  const { renderer, root } = setup([
    { id: "root", component: "Column", children: ["badge", "progress"] },
    { id: "badge", component: "Badge", label: { "@path": "/status" } },
    { id: "progress", component: "Progress", label: "Build", value: { "@path": "/percent" } },
  ], { status: "Ready", percent: 40 });
  assert.equal(renderer.updateDataModel({ status: "Done", percent: 50 }), true);
  assert.equal(root.children[0].children[0].textContent, "Done");
  assert.equal(root.children[0].children[1].children[1].attributes.value, "50");
});

test("component text is assigned as text, not interpreted as HTML", () => {
  const payload = "<img src=x onerror=alert(1)>";
  const { root } = setup([{ id: "text", component: "Text", text: payload }]);
  assert.equal(root.children[0].textContent, payload);
  assert.equal(root.children[0].children.length, 0);
});

test("@path and @local bindings read separate models and react to local changes", () => {
  const { state, root, renderer } = setup([
    { id: "root", component: "Column", children: ["server", "local", "slide"] },
    { id: "server", component: "Text", text: { "@path": "/title" } },
    { id: "local", component: "Text", text: { "@local": "/local/title" } },
    { id: "slide", component: "Text", text: "Slide", visible: { "@local": "/local/showSlide" } },
  ], { title: "Server title", presentation: { showSlide: false } });
  state.localModel.local = { title: "Browser draft", showSlide: false };
  root.children = [];
  renderer.renderTree(root);
  assert.equal(root.children[0].children[0].textContent, "Server title");
  assert.equal(root.children[0].children[1].textContent, "Browser draft");
  assert.equal(root.children[0].children.length, 2);
  state.localModel.local.showSlide = true;
  root.textContent = "";
  renderer.renderTree(root);
  assert.equal(root.children[0].children.length, 3);
  const context = renderer.resolveContext({ server: { "@path": "/title" }, local: { "@local": "/local/title" } });
  assert.equal(context.server, "Server title");
  assert.deepEqual(context.local, { "@local": "/local/title" });
});

test("DataTable renders a semantic, keyboard-focusable table with escaped cells", () => {
  const { root } = setup([
    {
      id: "table",
      component: "DataTable",
      caption: "Query results",
      columns: [
        { key: "name", label: "Name" },
        { key: "count", label: "Count", align: "end" },
      ],
      rows: { "@path": "/results" },
    },
  ], { results: [{ name: "<script>alert(1)</script>", count: 7 }, { name: null }] });

  const region = root.children[0];
  assert.equal(region.attributes.role, "region");
  assert.equal(region.attributes.tabindex, "0");
  assert.equal(region.attributes["aria-label"], "Query results");
  const table = region.children[0];
  assert.equal(table.tagName, "table");
  const [caption, head, body] = table.children;
  assert.equal(caption.tagName, "caption");
  assert.equal(caption.textContent, "Query results");
  assert.equal(head.children[0].children[0].attributes.scope, "col");
  assert.equal(head.children[0].children[1].className, "a2-datatable-align-end");
  assert.equal(body.children[0].children[0].textContent, "<script>alert(1)</script>");
  assert.equal(body.children[0].children[1].textContent, "7");
  assert.equal(body.children[1].children[0].textContent, "—");
  assert.equal(body.children[1].children[1].textContent, "—");
});

test("DataTable uses the empty state for missing or empty rows", () => {
  for (const rows of [undefined, []]) {
    const dataModel = rows === undefined ? {} : { results: rows };
    const { root } = setup([
      {
        id: "table",
        component: "DataTable",
        caption: "Results",
        columns: [{ key: "name", label: "Name" }],
        rows: { "@path": "/results" },
        emptyText: "Nothing found",
      },
    ], dataModel);
    assert.equal(root.children[0].className, "a2-datatable-empty");
    assert.equal(root.children[0].children.at(-1).textContent, "Nothing found");
  }
});

test("nested data bindings resolve escaped JSON pointer tokens", () => {
  const { renderer, root } = setup([
    { id: "root", component: "Column", children: ["text"] },
    { id: "text", component: "Text", text: { "@path": "/a~1b/~0status/0" } },
  ], { "a/b": { "~status": ["Ready"] } });
  assert.equal(root.children[0].children[0].textContent, "Ready");
  assert.equal(renderer.resolveContext({ current: { "@path": "/a~1b/~0status/0" } }).current, "Ready");
});

test("unknown components render a bounded, visible fallback", () => {
  const { root } = setup([{ id: "future", component: "MadeUp" }]);
  assert.equal(root.children[0].textContent, "[unsupported component: MadeUp]");
});

test("TextField and CheckBox edits update local data model values", () => {
  const { state, root } = setup([
    { id: "root", component: "Column", children: ["name", "enabled"] },
    { id: "name", component: "TextField", label: "Name", value: { "@path": "/form/name" } },
    { id: "enabled", component: "CheckBox", label: "Enabled", checked: { "@path": "/form/enabled" } },
  ], { form: { name: "Ada", enabled: false } });

  const field = root.children[0].children[0].children[1];
  const checkbox = root.children[0].children[1].children[0];
  assert.equal(field.value, "Ada");
  assert.equal(root.children[0].children[0].children[0].htmlFor, "a2tf-name");
  assert.equal(field.id, "a2tf-name");
  assert.equal(checkbox.checked, false);
  field.value = "Grace";
  field.listeners.input();
  checkbox.checked = true;
  checkbox.listeners.change();
  assert.equal(state.dataModel.form.name, "Grace");
  assert.equal(state.dataModel.form.enabled, true);
});

test("editable bindings reject root and invalid array paths without partial mutation", () => {
  const { state, root } = setup([
    { id: "root", component: "Column", children: ["root-edit", "array-edit", "array-check"] },
    { id: "root-edit", component: "TextField", label: "Root", value: { "@path": "/" } },
    { id: "array-edit", component: "TextField", label: "Array", value: { "@path": "/items/2/name" } },
    { id: "array-check", component: "CheckBox", label: "Array check", checked: { "@path": "/items/01/ok" } },
  ], { items: [{ name: "existing" }] });

  const row = root.children[0];
  const rootInput = row.children[0].children[1];
  const invalidArrayInput = row.children[1].children[1];
  const invalidCheckbox = row.children[2].children[0];
  rootInput.value = "overwrite";
  invalidArrayInput.value = "overwrite";
  invalidCheckbox.checked = true;
  assert.doesNotThrow(() => rootInput.input());
  assert.doesNotThrow(() => invalidArrayInput.input());
  assert.doesNotThrow(() => invalidCheckbox.change());
  assert.deepEqual(state.dataModel, { items: [{ name: "existing" }] });

  assert.equal(row.children.length, 3);
});

test("editable bindings create missing object paths and update existing canonical array indices", () => {
  const { state, root } = setup([
    { id: "root", component: "Column", children: ["object-edit", "array-edit"] },
    { id: "object-edit", component: "TextField", label: "New", value: { "@path": "/profile/name" } },
    { id: "array-edit", component: "TextField", label: "Item", value: { "@path": "/items/0/name" } },
  ], { items: [{ name: "Before" }] });
  const objectInput = root.children[0].children[0].children[1];
  const arrayInput = root.children[0].children[1].children[1];
  objectInput.value = "Ada";
  arrayInput.value = "After";
  objectInput.input();
  arrayInput.input();
  assert.equal(state.dataModel.profile.name, "Ada");
  assert.equal(state.dataModel.items[0].name, "After");
});

test("TextField and CheckBox have accessible label association and name attributes", () => {
  const { root } = setup([
    { id: "root", component: "Column", children: ["name", "enabled"] },
    { id: "name", component: "TextField", label: "Name", value: { "@path": "/form/name" } },
    { id: "enabled", component: "CheckBox", label: "Enabled", checked: { "@path": "/form/enabled" } },
  ], { form: { name: "", enabled: false } });

  const field = root.children[0].children[0].children[1];
  const fieldLabel = root.children[0].children[0].children[0];
  const checkbox = root.children[0].children[1].children[0];
  const checkboxLabel = root.children[0].children[1].children[1];
  assert.equal(field.name, "a2tf-name");
  assert.equal(fieldLabel.htmlFor, field.id);
  assert.equal(checkbox.name, "a2cb-enabled");
  assert.equal(checkboxLabel.htmlFor, checkbox.id);
});

test("TextField and CheckBox fall back to aria-label when label text is empty", () => {
  const { root } = setup([
    { id: "root", component: "Column", children: ["blank", "empty-cb"] },
    { id: "blank", component: "TextField", label: "", value: { "@path": "/form/name" } },
    { id: "empty-cb", component: "CheckBox", label: "", checked: { "@path": "/form/ok" } },
  ], { form: { name: "", ok: false } });

  const field = root.children[0].children[0].children[1];
  const checkbox = root.children[0].children[1].children[0];
  assert.equal(field.attributes["aria-label"], "blank");
  assert.equal(checkbox.attributes["aria-label"], "empty-cb");
});

test("Button fires current action only; stale button events are ignored after rerender", () => {
  const actions = [];
  const state = {
    components: [{ id: "submit", component: "Button", label: "Save", action: { event: { name: "save" } } }],
    dataModel: {},
  };
  const root = new Element("main");
  const renderer = createRenderer(state, action => actions.push(action));
  renderer.renderTree(root);
  const oldButton = root.children[0];
  oldButton.listeners.click();
  assert.equal(actions.length, 1);
  state.components = [{ id: "submit", component: "Button", label: "Send", action: { event: { name: "send" } } }];
  root.textContent = "";
  root.children = [];
  renderer.renderTree(root);
  oldButton.listeners.click();
  root.children[0].listeners.click();
  assert.equal(actions.length, 2);
  assert.equal(actions[1].action.event.name, "send");
});

test("missing and invalid bound values use safe fallbacks", () => {
  const { root, renderer } = setup([
    { id: "root", component: "Column", children: ["badge", "progress", "text"] },
    { id: "badge", component: "Badge", label: { "@path": "/status" } },
    { id: "progress", component: "Progress", label: "Build", value: { "@path": "/progress" } },
    { id: "text", component: "Text", text: { "@path": "/missing" } },
  ], { status: 3, progress: "25" });
  const children = root.children[0].children;
  assert.equal(children[0].textContent, "—");
  assert.equal(children[1].children[2].textContent, "In progress");
  assert.equal(children[2].textContent, "");
  assert.equal(renderer.pointerGet({ list: ["first"] }, "/list/01"), undefined);
});

test("literal visibility hides entire component subtree and is restored on rerender", () => {
  const { root, renderer, state } = setup([
    { id: "root", component: "Column", children: ["slide1", "slide2"] },
    { id: "slide1", component: "Card", title: "First", visible: true, children: ["one"] },
    { id: "one", component: "Text", text: "Slide one" },
    { id: "slide2", component: "Card", title: "Second", visible: false, children: ["two"] },
    { id: "two", component: "Text", text: "Slide two" },
  ]);
  assert.equal(root.children[0].children.length, 1);
  assert.equal(root.children[0].children[0].children[1].textContent, "Slide one");
  state.components.find(c => c.id === "slide1").visible = false;
  state.components.find(c => c.id === "slide2").visible = true;
  root.children = [];
  renderer.renderTree(root);
  assert.equal(root.children[0].children.length, 1);
  assert.equal(root.children[0].children[0].children[1].textContent, "Slide two");
});

test("local action host callback runs after state change and stale listeners are invalidated", () => {
  const calls = [];
  const state = {
    components: [{ id: "next", component: "Button", label: "Next", action: { local: { operation: "increment", path: "/local/presentation/currentSlide", delta: 1, min: 0, max: 2 } } }],
    dataModel: {},
    localModel: { local: { presentation: { currentSlide: 0 } } },
  };
  const root = new Element("main");
  const renderer = createRenderer(state, () => assert.fail("local action must not fire agent callback"), {
    onLocalChange: info => {
      calls.push(info.state.localModel.local.presentation.currentSlide);
      root.textContent = "";
      renderer.renderTree(root);
    },
  });
  renderer.renderTree(root);
  const staleButton = root.children[0];
  staleButton.click();
  assert.deepEqual(calls, [1]);
  staleButton.click();
  assert.deepEqual(calls, [1]);
  root.children[0].click();
  assert.deepEqual(calls, [1, 2]);
});

test("local setPath and increment buttons update navigation without firing agent actions", () => {
  const agentActions = [];
  const { root, state } = setup([
    { id: "root", component: "Column", children: ["prev", "next"] },
    { id: "prev", component: "Button", label: "Previous", action: { local: { operation: "increment", path: "/local/presentation/currentSlide", delta: -1, min: 0, max: 2 } } },
    { id: "next", component: "Button", label: "Next", action: { local: { operation: "increment", path: "/local/presentation/currentSlide", delta: 1, min: 0, max: 2 } } },
  ], { presentation: { currentSlide: 1 } }, action => agentActions.push(action));
  state.localModel.local = { presentation: { currentSlide: 1 } };
  const previous = root.children[0].children[0];
  const next = root.children[0].children[1];
  previous.click();
  assert.equal(state.localModel.local.presentation.currentSlide, 0);
  root.children[0].children[1].click();
  root.children[0].children[1].click();
  assert.equal(state.localModel.local.presentation.currentSlide, 2);
  assert.equal(agentActions.length, 0);
});

test("local increment honors a single explicit bound", () => {
  const { root, state } = setup([
    { id: "root", component: "Column", children: ["down", "up"] },
    { id: "down", component: "Button", label: "Down", action: { local: { operation: "increment", path: "/local/count", delta: -1, min: 0 } } },
    { id: "up", component: "Button", label: "Up", action: { local: { operation: "increment", path: "/local/count", delta: 1, max: 2 } } },
  ], { count: 0 });
  state.localModel.local = { count: 0 };
  root.children[0].children[0].click();
  assert.equal(state.localModel.local.count, 0);
  root.children[0].children[1].click();
  root.children[0].children[1].click();
  assert.equal(state.localModel.local.count, 2);
});

test("local increment refuses unbounded state and unknown fields", () => {
  const { root, state } = setup([
    { id: "root", component: "Column", children: ["unbounded", "extra"] },
    { id: "unbounded", component: "Button", label: "Unbounded", action: { local: { operation: "increment", path: "/local/count", delta: 1 } } },
    { id: "extra", component: "Button", label: "Extra", action: { local: { operation: "increment", path: "/local/count", delta: 1, min: 0, max: 9, eval: "no" } } },
  ], { count: 0 });
  state.localModel.local = { count: 0 };
  root.children[0].children[0].click();
  assert.equal(state.localModel.local.count, 0);
  root.children[0].children[1].click();
  assert.equal(state.localModel.local.count, 0);
});

test("local setPath accepts bounded scalars and local actions are not agent actions", () => {
  const sent = [];
  const { root, state } = setup([
    { id: "root", component: "Column", children: ["set", "decimal", "unsafe"] },
    { id: "set", component: "Button", label: "Set", action: { local: { operation: "setPath", path: "/local/presentation/currentSlide", value: 3 } } },
    { id: "decimal", component: "Button", label: "Decimal", action: { local: { operation: "setPath", path: "/local/presentation/currentSlide", value: 3.5 } } },
    { id: "unsafe", component: "Button", label: "Bad", action: { local: { operation: "setPath", path: "/local/presentation/currentSlide", value: { html: "<script>" } } } },
  ], { presentation: { currentSlide: 0 } }, action => sent.push(action));
  state.localModel.local = { presentation: { currentSlide: 0 } };
  root.children[0].children[0].click();
  assert.equal(state.localModel.local.presentation.currentSlide, 3);
  root.children[0].children[1].click();
  assert.equal(state.localModel.local.presentation.currentSlide, 3.5);
  root.children[0].children[2].click();
  assert.equal(state.localModel.local.presentation.currentSlide, 3.5);
  assert.equal(sent.length, 0);
});

test("input and append bindings do not permit prototype-pollution pointer segments", () => {
  const { state, root, renderer } = setup([
    { id: "field", component: "TextField", label: "Unsafe", value: { "@local": "/local/__proto__/polluted" } },
  ], {});
  const input = root.children[0].children[1];
  input.value = "attack";
  assert.equal(input.listeners.input, undefined);
  assert.equal({}.polluted, undefined);
  assert.equal(state.localModel.polluted, undefined);
  assert.equal(state.dataModel.polluted, undefined);
  renderer.appendLocalModel("/local/__proto__/polluted", "attack");
  assert.equal({}.polluted, undefined);
  assert.equal(state.localModel.polluted, undefined);
  assert.equal(state.dataModel.polluted, undefined);
  renderer.updateDataModel(JSON.parse('{"__proto__":{"polluted":"attack"}}'));
  assert.equal({}.polluted, undefined);
  assert.equal(state.dataModel.polluted, undefined);
  assert.equal(renderer.pointerGet({ safe: { constructor: "value" } }, "/safe/constructor"), undefined);
  assert.equal(renderer.pointerGet({}, "/safe/construct~1or"), undefined);
  assert.equal(renderer.pointerGet({}, "/safe/~2constructor"), undefined);
});

test("shared host slide sync initializes index, bounds selection, and updates counter", () => {
  const slides = [new Element("article"), new Element("article"), new Element("article")];
  slides.forEach(slide => { slide.classList.toggle = (name, on) => { slide[name] = on; }; });
  const counter = new Element("span");
  const surface = { querySelectorAll: selector => selector === ".a2-slide" ? slides : [] };
  const oldGet = document.getElementById;
  document.getElementById = id => id === "a2ui-slide-counter" ? counter : null;
  const source = require("node:fs").readFileSync(require.resolve("../../src/coding/modes/web/a2ui-presenter.js"), "utf8");
  const vm = require("node:vm");
  const hostWindow = {};
  const oldBody = document.body;
  document.body = new Element("body");
  document.body.classList.contains = () => false;
  vm.runInNewContext(source, { window: hostWindow, document, requestAnimationFrame: fn => fn() });
  const state = { localModel: { local: { presentation: { currentSlide: 9 } } } };
  hostWindow.syncA2uiSlides(surface, state);
  assert.deepEqual(slides.map(slide => slide.hidden), [true, true, false]);
  assert.equal(counter.textContent, "3 / 3");
  state.localModel.local.presentation.currentSlide = -4;
  hostWindow.syncA2uiSlides(surface, state);
  assert.deepEqual(slides.map(slide => slide.hidden), [false, true, true]);
  assert.equal(counter.textContent, "1 / 3");
  document.getElementById = oldGet;
  document.body = oldBody;
});

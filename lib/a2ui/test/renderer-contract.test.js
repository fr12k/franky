"use strict";

// Renderer contract tests — assert that createA2uiRenderer returns an object
// with all methods the host adapters (a2ui.js, a2ui.html) depend on.
// If a method is renamed or removed, this test fails before hosts break.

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
    this.classList = { add: () => {}, toggle: () => {} };
  }
  append(...nodes) { for (const node of nodes) this.appendChild(node); }
  appendChild(node) { this.children.push(node); return node; }
  set textContent(value) { this._textContent = String(value); this.children = []; }
  get textContent() { return this._textContent || ""; }
  setAttribute(key, value) { this.attributes[key] = String(value); }
  removeAttribute(key) { delete this.attributes[key]; }
  addEventListener(name, callback) { this.listeners[name] = callback; }
  click() { this.listeners.click?.(); }
}

global.window = {};
const createRenderer = require("../renderer/a2ui-renderer.js");
global.document = { createElement: tag => new Element(tag) };

test("createA2uiRenderer returns an object with all expected methods", () => {
  const state = { components: [], dataModel: {}, localModel: {} };
  const renderer = createRenderer(state, () => {});

  // Core rendering.
  assert.equal(typeof renderer.renderTree, "function");
  assert.equal(typeof renderer.updateDataModel, "function");
  assert.equal(typeof renderer.appendDataModel, "function");

  // Pointer utilities.
  assert.equal(typeof renderer.pointerGet, "function");
  assert.equal(typeof renderer.pointerSet, "function");

  // Dynamic value resolution.
  assert.equal(typeof renderer.resolveDynamic, "function");
  assert.equal(typeof renderer.resolveContext, "function");

  // Merge utility.
  assert.equal(typeof renderer.deepMerge, "function");
});

test("renderTree produces DOM from a minimal component tree", () => {
  const state = {
    components: [
      { id: "root", component: "Column", children: ["txt"] },
      { id: "txt", component: "Text", text: "hello" },
    ],
    dataModel: {},
    localModel: {},
  };
  const renderer = createRenderer(state, () => {});
  const root = new Element("div");
  renderer.renderTree(root);
  assert.equal(root.children.length, 1);
  assert.equal(root.children[0].children[0].textContent, "hello");
});

test("renderer accepts options.onLocalChange callback", () => {
  const state = {
    components: [
      { id: "btn", component: "Button", label: "Go", action: { local: { operation: "setPath", path: "/local/x", value: 1 } } },
    ],
    dataModel: {},
    localModel: { local: {} },
  };
  let callbackCalled = false;
  const renderer = createRenderer(state, () => {}, {
    onLocalChange: () => { callbackCalled = true; },
  });
  const root = new Element("div");
  renderer.renderTree(root);
  root.children[0].click();
  assert.equal(callbackCalled, true);
});

test("renderer is stateless across instances", () => {
  const state1 = { components: [], dataModel: { a: 1 }, localModel: {} };
  const state2 = { components: [], dataModel: { a: 2 }, localModel: {} };
  const r1 = createRenderer(state1, () => {});
  const r2 = createRenderer(state2, () => {});
  assert.equal(r1.pointerGet(state1.dataModel, "/a"), 1);
  assert.equal(r2.pointerGet(state2.dataModel, "/a"), 2);
});

test("renderer handles empty component list without error", () => {
  const state = { components: [], dataModel: {}, localModel: {} };
  const renderer = createRenderer(state, () => {});
  const root = new Element("div");
  assert.doesNotThrow(() => renderer.renderTree(root));
  assert.equal(root.children.length, 0);
});

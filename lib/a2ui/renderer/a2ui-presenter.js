"use strict";

// Shared presenter host behavior. This is host glue, not an A2UI catalog component.
window.syncA2uiSlides = function (surfaceEl, state) {

  if (typeof surfaceEl.querySelectorAll !== "function") return;
  const slides = Array.from(surfaceEl.querySelectorAll(".a2-slide"));
  if (slides.length && !Number.isSafeInteger(state.localModel?.local?.presentation?.currentSlide)) {
    if (!state.localModel.local) state.localModel.local = {};
    if (!state.localModel.local.presentation) state.localModel.local.presentation = {};
    state.localModel.local.presentation.currentSlide = 0;
  }
  const rawIndex = Number(state.localModel?.local?.presentation?.currentSlide ?? 0);
  const current = Math.max(0, Math.min(slides.length - 1, Number.isFinite(rawIndex) ? Math.trunc(rawIndex) : 0));
  let currentSlide = null;
  const counter = document.getElementById("a2ui-slide-counter");
  if (counter) counter.textContent = slides.length ? `${current + 1} / ${slides.length}` : "";
  slides.forEach((slide, index) => {
    const visible = index === current;
    slide.hidden = !visible;
    slide.classList.toggle("a2-slide-current", visible);
    if (visible) currentSlide = slide;
  });
  if (currentSlide && document.body.classList.contains("a2ui-presenter")) {
    requestAnimationFrame(() => currentSlide.scrollIntoView({ block: "nearest", behavior: "smooth" }));
  }
};

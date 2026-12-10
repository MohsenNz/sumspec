(() => {
  const viewer = document.querySelector('.overview-viewer');
  const canvas = viewer.querySelector('.overview-canvas');
  const svg = canvas.querySelector('svg');
  const zoomLevel = viewer.querySelector('output');
  const fullscreen = viewer.querySelector('[data-fullscreen]');
  const { x, y, width, height } = svg.viewBox.baseVal;
  const fit = { x, y, width, height };
  let view = { ...fit };
  let drag = null;
  let dragged = false;

  function draw() {
    svg.setAttribute('viewBox', [view.x, view.y, view.width, view.height].join(' '));
    zoomLevel.textContent = Math.round(100 * fit.width / view.width) + '%';
  }

  function zoom(factor, point = { x: view.x + view.width / 2, y: view.y + view.height / 2 }) {
    const width = Math.max(fit.width / 12, Math.min(fit.width * 3, view.width / factor));
    const ratio = width / view.width;
    view = {
      x: point.x - (point.x - view.x) * ratio,
      y: point.y - (point.y - view.y) * ratio,
      width,
      height: view.height * ratio,
    };
    draw();
  }

  function reset() {
    view = { ...fit };
    draw();
  }

  function pan(dx, dy) {
    view.x += dx;
    view.y += dy;
    draw();
  }

  viewer.querySelector('[data-zoom=in]').addEventListener('click', () => zoom(1.25));
  viewer.querySelector('[data-zoom=out]').addEventListener('click', () => zoom(0.8));
  viewer.querySelector('[data-zoom=fit]').addEventListener('click', reset);

  canvas.addEventListener('wheel', event => {
    if (!viewer.contains(document.activeElement) && !event.ctrlKey && !event.metaKey && !isExpanded()) return;
    const matrix = svg.getScreenCTM();
    if (!matrix) return;
    event.preventDefault();
    const point = new DOMPoint(event.clientX, event.clientY).matrixTransform(matrix.inverse());
    zoom(event.deltaY < 0 ? 1.15 : 1 / 1.15, point);
  }, { passive: false });

  canvas.addEventListener('pointerdown', event => {
    if (!event.isPrimary || event.button !== 0) return;
    dragged = false;
    drag = { id: event.pointerId, x: event.clientX, y: event.clientY };
  });
  canvas.addEventListener('pointermove', event => {
    if (drag?.id !== event.pointerId) return;
    const dx = event.clientX - drag.x;
    const dy = event.clientY - drag.y;
    if (!dragged && Math.hypot(dx, dy) < 4) return;
    const matrix = svg.getScreenCTM();
    if (!matrix) return;
    if (!dragged) canvas.setPointerCapture(event.pointerId);
    dragged = true;
    drag = { id: event.pointerId, x: event.clientX, y: event.clientY };
    pan(-dx / matrix.a, -dy / matrix.d);
  });
  for (const name of ['pointerup', 'pointercancel', 'lostpointercapture']) {
    canvas.addEventListener(name, event => { if (drag?.id === event.pointerId) drag = null; });
  }
  canvas.addEventListener('pointerleave', () => { if (!dragged) drag = null; });

  canvas.addEventListener('keydown', event => {
    const keys = {
      '+': () => zoom(1.25), '=': () => zoom(1.25), '-': () => zoom(0.8), '0': reset,
      ArrowLeft: () => pan(-view.width / 12, 0), ArrowRight: () => pan(view.width / 12, 0),
      ArrowUp: () => pan(0, -view.height / 12), ArrowDown: () => pan(0, view.height / 12),
    };
    if (Object.hasOwn(keys, event.key)) {
      event.preventDefault();
      keys[event.key]();
    }
  });

  function isExpanded() {
    return document.fullscreenElement === viewer || viewer.classList.contains('expanded');
  }

  function updateFullscreen() {
    fullscreen.textContent = isExpanded() ? 'Exit full screen' : 'Full screen';
    fullscreen.setAttribute('aria-pressed', String(isExpanded()));
  }

  async function closeFullscreen() {
    if (document.fullscreenElement === viewer) await document.exitFullscreen();
    viewer.classList.remove('expanded');
    updateFullscreen();
  }

  fullscreen.addEventListener('click', async () => {
    if (isExpanded()) {
      await closeFullscreen();
    } else {
      try { await viewer.requestFullscreen(); }
      catch { viewer.classList.add('expanded'); }
      updateFullscreen();
    }
  });
  document.addEventListener('fullscreenchange', updateFullscreen);
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && viewer.classList.contains('expanded')) closeFullscreen();
  });
  updateFullscreen();

  canvas.addEventListener('click', async event => {
    if (dragged && event.detail !== 0) {
      event.preventDefault();
      return;
    }
    const link = event.target.closest('a');
    const href = link?.getAttribute('href') ?? link?.getAttribute('xlink:href');
    if (!href?.startsWith('#')) return;
    const target = document.getElementById(href.slice(1));
    if (!target) return;
    event.preventDefault();
    if (isExpanded()) await closeFullscreen();
    const details = target.matches('details') ? target : target.querySelector('details');
    if (details) details.open = true;
    const heading = target.querySelector('h2, summary');
    if (heading) {
      heading.tabIndex = -1;
      heading.focus({ preventScroll: true });
    }
    location.hash = href;
    target.scrollIntoView();
  });
})();

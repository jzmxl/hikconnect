// Positions are measured from the centre of the picture.
export const REST = Object.freeze({ scale: 1, x: 0, y: 0 });
const MAX_SCALE = 6;

const clamp = (n, limit) => Math.min(limit, Math.max(-limit, n)) || 0;

function fit({ scale, x, y }, { w, h }) {
  return { scale, x: clamp(x, (w * (scale - 1)) / 2), y: clamp(y, (h * (scale - 1)) / 2) };
}

export function zoomAt(view, factor, px, py, size) {
  const scale = Math.min(MAX_SCALE, Math.max(1, view.scale * factor));
  const k = scale / view.scale;
  return fit({ scale, x: px - (px - view.x) * k, y: py - (py - view.y) * k }, size);
}

export function pan(view, dx, dy, size) {
  return fit({ ...view, x: view.x + dx, y: view.y + dy }, size);
}

export function swipe(dx, dy) {
  const ax = Math.abs(dx);
  const ay = Math.abs(dy);
  if (ax < 10 && ay < 10) return 'tap';
  if (ax > 50 && ax > ay * 1.5) return dx < 0 ? 'next' : 'previous';
  if (dy > 80 && ay > ax * 1.5) return 'close';
  return null;
}

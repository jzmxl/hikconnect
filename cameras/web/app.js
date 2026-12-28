import { Player } from './player.js';
import { REST, zoomAt, pan, swipe } from './gestures.js';

const $ = (selector, root = document) => root.querySelector(selector);
const STILL_REFRESH_MS = 20_000;
const STILL_RETRY_MS = 3_000; // while there's nothing to show

let tiles = [];
let open = null; // the tile shown full screen
let sharp = null; // its full-quality player
let view = REST;

// ---- Talking to the server

class LoginNeeded extends Error {}

async function api(path, init) {
  const res = await fetch(path, { ...init, signal: AbortSignal.timeout(10_000) });
  if (res.status === 401) throw new LoginNeeded();
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return res;
}

function show(screen) {
  for (const id of ['login', 'problem', 'grid']) $(`#${id}`).hidden = id !== screen;
}

// ---- One camera in the grid

class Tile {
  takenAt = 0;
  stillLoadedAt = -Infinity;
  stillURL = '';

  constructor({ id, name, aspect }) {
    this.id = id;
    this.name = name;
    this.aspect = aspect;
    this.el = $('#tile').content.firstElementChild.cloneNode(true);
    this.frame = $('.frame', this.el);
    this.video = $('video', this.el);
    this.img = $('img', this.el);
    this.frame.style.setProperty('--aspect', aspect);
    $('.name', this.el).textContent = name;
    this.el.addEventListener('click', () => openViewer(this));
    this.player = new Player(this.video, `/api/cameras/${id}/webrtc?quality=low`, () => this.changed());
  }

  get live() {
    return this.player.state === 'live';
  }

  start() {
    this.loadStill();
    this.player.start();
  }

  changed() {
    this.el.classList.toggle('live', this.live);
    if (this.player.state === 'lost') this.loadStill();
    this.describe();
    if (open === this) syncViewer();
    const count = tiles.filter((t) => t.live).length;
    $('#summary').textContent = count ? `${count} live` : '';
  }

  async loadStill() {
    this.stillLoadedAt = performance.now();
    try {
      const res = await api(`/api/cameras/${this.id}/still`);
      const blob = await res.blob();
      this.takenAt = Date.now() - 1000 * Number(res.headers.get('X-Still-Age'));
      URL.revokeObjectURL(this.stillURL);
      this.stillURL = URL.createObjectURL(blob);
      this.img.src = this.stillURL;
      this.img.hidden = false;
      if (open === this) syncViewer();
    } catch (e) {
      if (e instanceof LoginNeeded) signedOut();
    }
    this.describe();
  }

  get status() {
    if (this.live) return 'Live';
    if (this.player.state === 'blocked') return 'Tap to play';
    if (this.takenAt) return age(Date.now() - this.takenAt);
    return this.player.state === 'lost' ? 'No picture' : 'Connecting';
  }

  describe() {
    const el = $('.status', this.el);
    if (el.textContent !== this.status) el.textContent = this.status;
  }

  tick() {
    const wait = this.takenAt ? STILL_REFRESH_MS : STILL_RETRY_MS;
    if (!this.live && performance.now() - this.stillLoadedAt > wait) this.loadStill();
    this.describe();
  }
}

function age(ms) {
  const s = Math.max(0, Math.round(ms / 1000));
  if (s < 60) return `${s}s ago`;
  if (s < 3600) return `${Math.floor(s / 60)}m ago`;
  return `${Math.floor(s / 3600)}h ago`;
}

// ---- Full screen

const viewer = $('#viewer');
const stage = $('#stage');
const frame = $('.frame', stage);
const soft = $('#soft');
const hd = $('#hd');

function openViewer(tile) {
  sharp?.stop();
  open = tile;
  setView(REST);
  frame.style.setProperty('--aspect', tile.aspect);
  $('#viewer-name').textContent = tile.name;
  viewer.hidden = false;
  viewer.classList.remove('bare');
  $('#screen').inert = true;
  sharp = new Player(hd, `/api/cameras/${tile.id}/webrtc?quality=high`, syncViewer);
  sharp.start();
  syncViewer();
}

function closeViewer() {
  if (!open) return;
  const { el } = open;
  sharp.stop();
  open = sharp = null;
  soft.srcObject = null;
  viewer.hidden = true;
  $('#screen').inert = false;
  el.focus({ preventScroll: true });
}

// The small stream is borrowed from the grid, so it's on screen instantly.
function syncViewer() {
  if (!open) return;
  const stream = open.live ? open.video.srcObject : null;
  if (soft.srcObject !== stream) {
    soft.srcObject = stream;
    if (stream) soft.play().catch(() => {});
  }
  const isSharp = sharp?.state === 'live';
  frame.classList.toggle('live', open.live);
  frame.classList.toggle('sharp', isSharp);
  viewer.classList.toggle('live', isSharp || open.live);
  const img = $('img', frame);
  img.hidden = !open.stillURL;
  if (open.stillURL && img.src !== open.stillURL) img.src = open.stillURL;
  $('#viewer-status').textContent = isSharp ? 'Live, full quality' : open.live ? 'Live' : open.status;
}

function step(by) {
  if (tiles.length < 2) return;
  openViewer(tiles[(tiles.indexOf(open) + by + tiles.length) % tiles.length]);
}

function setView(next, slide = 0) {
  view = next;
  frame.style.transform = `translate(${view.x + slide}px, ${view.y}px) scale(${view.scale})`;
}

const fingers = new Map();
let drag = null;

function middle() {
  const points = [...fingers.values()];
  const box = stage.getBoundingClientRect();
  const x = points.reduce((n, p) => n + p.x, 0) / points.length;
  const y = points.reduce((n, p) => n + p.y, 0) / points.length;
  const spread = points.length > 1 ? Math.hypot(points[0].x - points[1].x, points[0].y - points[1].y) : 0;
  return { x: x - box.left - box.width / 2, y: y - box.top - box.height / 2, spread };
}

stage.addEventListener('pointerdown', (e) => {
  stage.setPointerCapture(e.pointerId);
  fingers.set(e.pointerId, { x: e.clientX, y: e.clientY });
  if (fingers.size === 1) drag = { dx: 0, dy: 0, zoomed: view.scale > 1, pinched: false };
  else if (drag) drag.pinched = true;
});

stage.addEventListener('pointermove', (e) => {
  if (!fingers.has(e.pointerId) || !drag) return;
  const before = middle();
  fingers.set(e.pointerId, { x: e.clientX, y: e.clientY });
  const after = middle();
  const size = { w: frame.offsetWidth, h: frame.offsetHeight };
  const dx = after.x - before.x;
  const dy = after.y - before.y;
  drag.dx += dx;
  drag.dy += dy;
  if (fingers.size > 1 && before.spread > 0) {
    setView(pan(zoomAt(view, after.spread / before.spread, after.x, after.y, size), dx, dy, size));
  } else if (view.scale > 1) {
    setView(pan(view, dx, dy, size));
  } else if (!drag.pinched) {
    setView(REST, drag.dx);
  }
});

function lift(e) {
  if (!fingers.delete(e.pointerId) || fingers.size || !drag) return;
  const { dx, dy, zoomed, pinched } = drag;
  drag = null;
  setView(view);
  if (e.type === 'pointercancel' || pinched) return;
  const what = swipe(dx, dy);
  if (what === 'tap') viewer.classList.toggle('bare');
  else if (zoomed) return;
  else if (what === 'close') closeViewer();
  else if (what) step(what === 'next' ? 1 : -1);
}
stage.addEventListener('pointerup', lift);
stage.addEventListener('pointercancel', lift);

$('#close').addEventListener('click', closeViewer);
document.addEventListener('keydown', (e) => {
  if (!open) return;
  if (e.key === 'Escape') closeViewer();
  if (e.key === 'ArrowRight') step(1);
  if (e.key === 'ArrowLeft') step(-1);
});
document.addEventListener('pointerup', () => {
  for (const t of tiles) t.player.resume();
  sharp?.resume();
});

// ---- Starting, stopping and signing in

function stopAll() {
  sharp?.stop();
  for (const t of tiles) t.player.stop();
}

function signedOut() {
  closeViewer();
  stopAll();
  tiles = [];
  $('#grid').replaceChildren();
  show('login');
}

async function load() {
  try {
    const cameras = await (await api('/api/cameras')).json();
    stopAll();
    tiles = cameras.map((c) => new Tile(c));
    $('#grid').replaceChildren(...tiles.map((t) => t.el));
    show('grid');
    for (const t of tiles) t.start();
  } catch (e) {
    if (e instanceof LoginNeeded) signedOut();
    else if (!tiles.length) show('problem');
  }
}

$('#login').addEventListener('submit', async (e) => {
  e.preventDefault();
  const button = $('#login button');
  const error = $('#login-error');
  error.textContent = '';
  button.disabled = true;
  try {
    await api('/api/login', { method: 'POST', body: JSON.stringify({ password: $('#password').value }) });
    $('#password').value = '';
    await load();
  } catch (err) {
    error.textContent =
      err instanceof LoginNeeded ? 'That password isn’t right. Try again.' : 'Can’t reach your cameras box. Try again.';
  } finally {
    button.disabled = false;
  }
});

$('#retry').addEventListener('click', load);

document.addEventListener('visibilitychange', () => {
  if (document.hidden) {
    stopAll();
  } else if (tiles.length) {
    for (const t of tiles) t.start();
    sharp?.start();
  } else if ($('#login').hidden) {
    load();
  }
});

setInterval(() => {
  if (document.hidden) return;
  for (const t of tiles) t.tick();
  syncViewer();
}, 1000);

load();

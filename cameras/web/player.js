const FIRST_FRAME_MS = 10_000;
const STALL_MS = 3_000; // stop calling it live
const GIVE_UP_MS = 8_000; // reconnect
const MAX_RETRY_MS = 8_000;

// Player keeps one live stream running in one <video>, reconnecting whenever
// frames stop. It reports 'connecting', 'live', 'blocked' (the phone wants a
// tap before it plays video) or 'lost'.
export class Player {
  #video;
  #url;
  #onState;
  #run = null;
  #failures = 0;
  state = 'idle';

  constructor(video, url, onState) {
    this.#video = video;
    this.#url = url;
    this.#onState = onState;
  }

  start() {
    if (this.#run) return;
    this.#failures = 0;
    this.#connect();
  }

  stop() {
    this.#end();
    this.#set('idle');
  }

  // Called from a tap, which is when phones allow blocked video to start.
  resume() {
    if (this.state === 'blocked') this.#video.play().catch(() => {});
  }

  #set(state) {
    if (this.state === state) return;
    this.state = state;
    this.#onState(state);
  }

  #end() {
    const run = this.#run;
    if (!run) return;
    this.#run = null;
    clearInterval(run.watchdog);
    clearTimeout(run.retry);
    run.abort.abort();
    run.pc?.close();
    this.#video.srcObject = null;
  }

  #fail(run) {
    if (this.#run !== run) return;
    this.#end();
    this.#set('lost');
    const wait = Math.min(MAX_RETRY_MS, 500 * 2 ** this.#failures++);
    const next = { abort: new AbortController() };
    next.retry = setTimeout(() => this.#connect(), wait);
    this.#run = next;
  }

  async #connect() {
    const pc = new RTCPeerConnection({ bundlePolicy: 'max-bundle' });
    const run = { pc, abort: new AbortController(), frames: 0, movedAt: performance.now() };
    this.#run = run;
    if (this.state !== 'lost') this.#set('connecting');
    const current = () => this.#run === run;

    run.watchdog = setInterval(async () => {
      let frames = 0;
      for (const s of (await pc.getStats()).values()) {
        if (s.type === 'inbound-rtp' && s.kind === 'video') frames = s.framesDecoded ?? 0;
      }
      if (!current()) return;
      const now = performance.now();
      if (frames !== run.frames) {
        run.frames = frames;
        run.movedAt = now;
        if (run.stalled) this.#set('live');
        run.stalled = false;
        return;
      }
      const still = now - run.movedAt;
      if (still > (frames ? GIVE_UP_MS : FIRST_FRAME_MS)) {
        this.#fail(run);
      } else if (this.state === 'live' && still > STALL_MS) {
        run.stalled = true;
        this.#set('lost');
      }
    }, 500);

    pc.addEventListener('connectionstatechange', () => {
      if (pc.connectionState === 'failed') this.#fail(run);
    });

    pc.addEventListener('track', ({ track }) => {
      if (!current()) return;
      const video = this.#video;
      video.srcObject = new MediaStream([track]);
      const live = () => {
        if (!current()) return;
        this.#failures = 0;
        this.#set('live');
      };
      if (video.requestVideoFrameCallback) video.requestVideoFrameCallback(live);
      else video.addEventListener('playing', live, { once: true });
      video.play().catch((e) => {
        if (current() && e.name === 'NotAllowedError') this.#set('blocked');
      });
    });

    try {
      pc.addTransceiver('video', { direction: 'recvonly' });
      await pc.setLocalDescription();
      const res = await fetch(this.#url, {
        method: 'POST',
        body: pc.localDescription.sdp,
        signal: run.abort.signal,
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const sdp = await res.text();
      if (current()) await pc.setRemoteDescription({ type: 'answer', sdp });
    } catch {
      this.#fail(run);
    }
  }
}

// End-to-end test. A second go2rtc plays the part of the NVR, with H.264 test
// patterns behind a login, and Chromium plays the part of the phone.
//
//   node e2e/run.js [folder for screenshots]
//   IMAGE=cameras node e2e/run.js     to test a built container instead
//   GOP=25 node e2e/run.js            to use a different I-frame interval
//
// Needs Go, ffmpeg, Playwright and go2rtc v1.11.0 on the PATH.
const { spawn, execFileSync } = require('node:child_process');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { chromium } = require('playwright');

const shots = process.argv[2];
const GOP = process.env.GOP || 50; // frames between whole frames, at 25 a second
const APP = 'http://127.0.0.1:18480';
const NVR_PASSWORD = 'p@ss/w#rd:1';
const APP_PASSWORD = 'correct horse';
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'cameras-e2e-'));
const running = new Set();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function run(name, cmd, args, env) {
  const p = spawn(cmd, args, { env: { ...process.env, ...env }, detached: true });
  p.log = '';
  for (const s of [p.stdout, p.stderr]) s.on('data', (d) => (p.log += d));
  p.on('exit', () => running.delete(p));
  p.label = name;
  running.add(p);
  return p;
}
const kill = (p, signal = 'SIGKILL') => { try { process.kill(-p.pid, signal); } catch {} };

// Streams 101 and 102 are channel 1, as on a Hikvision NVR. Channel 4 has no
// small stream. Channel 3 is 4:3.
const patterns = {
  101: ['1280x720', 0], 102: ['640x480', 0],
  201: ['1280x720', 90], 202: ['640x480', 90],
  301: ['960x720', 180], 302: ['640x480', 180],
  401: ['1280x720', 270],
};

function startNVR() {
  const streams = {};
  for (const [id, [size, hue]] of Object.entries(patterns)) {
    streams[`Streaming/Channels/${id}`] =
      `exec:ffmpeg -hide_banner -loglevel error -re -f lavfi -i testsrc2=size=${size}:rate=25,hue=h=${hue} ` +
      `-c:v libx264 -preset ultrafast -tune zerolatency -profile:v main -pix_fmt yuv420p -g ${GOP} -metadata title=ch${id} -f rtsp {output}`;
  }
  const config = path.join(tmp, 'nvr.json');
  fs.writeFileSync(config, JSON.stringify({
    log: { level: 'warn' }, api: { listen: '' }, webrtc: { listen: '' },
    rtsp: { listen: '127.0.0.1:18554', username: 'viewer', password: NVR_PASSWORD },
    streams, preload: Object.fromEntries(Object.keys(streams).map((s) => [s, 'video'])),
  }));
  return run('nvr', 'go2rtc', ['-config', config]);
}

function startApp() {
  const data = path.join(tmp, 'data');
  fs.mkdirSync(data, { recursive: true });
  fs.writeFileSync(path.join(data, 'options.json'), JSON.stringify({
    nvr_host: '127.0.0.1:18554', nvr_username: 'viewer', nvr_password: NVR_PASSWORD,
    app_password: APP_PASSWORD, port: 18480,
    cameras: [{ name: 'Drive', channel: 1 }, { name: 'Side gate', channel: 2 },
      { name: 'Garden', channel: 3 }, { name: '', channel: 4 }],
  }));
  if (process.env.IMAGE) {
    return run('app', 'docker', ['run', '--rm', '--init', '--network=host', `--volume=${data}:/data`, process.env.IMAGE]);
  }
  return run('app', path.join(tmp, 'cameras'), ['-data', data]);
}

function ffmpegPids(id) {
  const out = execFileSync('pgrep', ['-f', `title=ch${id} `]).toString();
  return out.trim().split('\n').map(Number);
}

const results = [];
async function check(name, fn) {
  const t = Date.now();
  const note = await fn();
  results.push(name);
  console.log(`ok  ${name}${note ? `: ${note}` : ''} (${((Date.now() - t) / 1000).toFixed(1)}s)`);
}

async function main() {
  if (!process.env.IMAGE) execFileSync('go', ['build', '-o', path.join(tmp, 'cameras'), '.'], { cwd: path.join(__dirname, '..', 'cameras') });
  const app = startApp(); // before the NVR, on purpose

  const browser = await chromium.launch();
  const phone = { viewport: { width: 402, height: 874 }, deviceScaleFactor: 2, hasTouch: true, isMobile: true };
  const page = await (await browser.newContext(phone)).newPage();
  const errors = [];
  page.on('pageerror', (e) => errors.push(e.message));
  const tile = (n) => page.locator('.tile').nth(n);
  const live = (n, timeout = 20_000) => page.locator(`.tile:nth-child(${n + 1}).live`).waitFor({ timeout });
  const shot = (name) => shots && page.screenshot({ path: path.join(shots, `${name}.png`) });

  await check('login refuses a wrong password, then remembers the right one', async () => {
    for (let i = 0; ; i++) {
      try { await page.goto(APP); break; } catch (e) { if (i > 50) throw e; await sleep(100); }
    }
    await page.fill('#password', 'wrong password');
    await page.click('#login button');
    await page.getByText('That password isn’t right').waitFor();
    await shot('login');
    await page.fill('#password', APP_PASSWORD);
    await page.click('#login button');
    await tile(3).waitFor();
    assert.equal(await tile(3).locator('.name').textContent(), 'Camera 4');
  });

  let nvr;
  await check('cameras appear by themselves when the NVR comes on later', async () => {
    await sleep(1500);
    assert.equal(await page.locator('.tile.live').count(), 0);
    nvr = startNVR();
    await Promise.all([live(0, 45_000), live(1, 45_000), live(2, 45_000)]);
  });

  await check('a camera with no small stream shows stills, and opens live', async () => {
    await page.waitForFunction(() => /ago$/.test(document.querySelectorAll('.tile .status')[3].textContent));
    await tile(3).click();
    await page.locator('#viewer .frame.sharp').waitFor();
    await page.click('#close');
  });

  await check('time to live video when reopening the page', async () => {
    const times = [];
    for (let i = 0; i < 6; i++) {
      await page.goto('about:blank');
      const t = performance.now();
      await page.goto(APP);
      await live(0);
      times.push(performance.now() - t);
      await sleep(330); // so tries don't line up with whole frames
    }
    times.sort((a, b) => a - b);
    assert.ok(times[3] < 2500, `too slow: ${times}`);
    return `median ${Math.round((times[2] + times[3]) / 2)}ms, best ${Math.round(times[0])}ms, worst ${Math.round(times[5])}ms`;
  });

  await check('stills are there before live video', async () => {
    await page.route('**/webrtc*', (r) => r.abort());
    await page.goto('about:blank');
    const t = performance.now();
    await page.goto(APP);
    await tile(0).locator('img').waitFor();
    const took = Math.round(performance.now() - t);
    assert.ok(took < 1000, `took ${took}ms`);
    assert.match(await tile(0).locator('.status').textContent(), /^\d+s ago$/);
    await shot('stills');
    await page.unroute('**/webrtc*');
    return `${took}ms`;
  });

  await check('full screen starts on the small stream, then sharpens', async () => {
    await page.goto(APP);
    await Promise.all([live(0), live(1), live(2)]);
    await sleep(600);
    await shot('grid');
    const t = performance.now();
    await tile(0).click();
    await page.locator('#viewer .frame.live').waitFor();
    const soft = Math.round(performance.now() - t);
    await page.locator('#viewer .frame.sharp').waitFor();
    const sharp = Math.round(performance.now() - t);
    assert.equal(await page.evaluate(() => document.querySelector('#hd').videoWidth), 1280);
    await sleep(300);
    await shot('viewer');
    return `small ${soft}ms, full ${sharp}ms`;
  });

  await check('a squashed small stream is shown in the camera’s true shape', async () => {
    const shape = () => page.evaluate(() => {
      const f = document.querySelector('#viewer .frame');
      return f.offsetWidth / f.offsetHeight;
    });
    assert.ok(Math.abs((await shape()) - 16 / 9) < 0.02);
    await page.keyboard.press('ArrowRight');
    await page.keyboard.press('ArrowRight');
    assert.equal(await page.textContent('#viewer-name'), 'Garden');
    assert.ok(Math.abs((await shape()) - 4 / 3) < 0.02, `got ${await shape()}`);
  });

  const cdp = await page.context().newCDPSession(page);
  const touch = (type, ...points) =>
    cdp.send('Input.dispatchTouchEvent', { type, touchPoints: points.map(([x, y], id) => ({ x, y, id })) });
  async function drag(from, to) {
    await touch('touchStart', from);
    for (let i = 1; i <= 5; i++) {
      await touch('touchMove', from.map((n, k) => n + ((to[k] - n) * i) / 5));
    }
    await touch('touchEnd');
  }

  await check('touch: swipe between cameras, pinch to zoom, swipe down to close', async () => {
    await drag([100, 440], [300, 445]);
    assert.equal(await page.textContent('#viewer-name'), 'Side gate');
    await drag([300, 440], [100, 445]);
    assert.equal(await page.textContent('#viewer-name'), 'Garden');
    await touch('touchStart', [180, 440], [220, 440]);
    for (let i = 1; i <= 5; i++) await touch('touchMove', [180 - i * 8, 440], [220 + i * 8, 440]);
    await touch('touchEnd');
    const scale = () => page.evaluate(() => new DOMMatrix(getComputedStyle(document.querySelector('#viewer .frame')).transform).a);
    assert.ok((await scale()) > 2.5, `zoomed to ${await scale()}`);
    await drag([200, 440], [100, 440]); // pans, doesn't change camera
    assert.equal(await page.textContent('#viewer-name'), 'Garden');
    await touch('touchStart', [100, 440], [300, 440]);
    for (let i = 1; i <= 5; i++) await touch('touchMove', [100 + i * 18, 440], [300 - i * 18, 440]);
    await touch('touchEnd');
    assert.equal(await scale(), 1);
    await drag([200, 300], [205, 500]);
    assert.equal(await page.locator('#viewer').isVisible(), false);
  });

  await check('a frozen camera stops claiming to be live, then recovers', async () => {
    await live(1);
    const pids = ffmpegPids(202);
    for (const pid of pids) process.kill(pid, 'SIGSTOP');
    await page.locator('.tile:nth-child(2):not(.live)').waitFor({ timeout: 5_000 });
    assert.match(await tile(1).locator('.status').textContent(), /ago$/);
    assert.ok(await page.locator('.tile:nth-child(1).live').count(), 'others must stay live');
    for (const pid of pids) try { process.kill(pid, 'SIGCONT'); } catch {} // the NVR may have replaced it
    await live(1, 30_000);
  });

  await check('streams stop in the background and restart on return', async () => {
    const setHidden = (hidden) => page.evaluate((h) => {
      Object.defineProperty(document, 'hidden', { configurable: true, value: h });
      document.dispatchEvent(new Event('visibilitychange'));
    }, hidden);
    await setHidden(true);
    assert.equal(await page.locator('.tile.live').count(), 0);
    await setHidden(false);
    await Promise.all([live(0), live(1), live(2)]);
  });

  await check('everything returns after the NVR restarts', async () => {
    kill(nvr);
    execFileSync('sh', ['-c', 'pkill -9 -f "title=ch[0-9]" || true']);
    await page.waitForFunction(() => !document.querySelector('.tile.live'), null, { timeout: 15_000 });
    nvr = startNVR();
    await Promise.all([live(0, 45_000), live(1, 45_000), live(2, 45_000)]);
  });

  await check('landscape fits the screen', async () => {
    await page.setViewportSize({ width: 874, height: 402 });
    await tile(0).click();
    await page.locator('#viewer .frame.sharp').waitFor();
    const box = await page.locator('#viewer .frame').boundingBox();
    assert.ok(box.height <= 402 && box.width <= 874);
    await shot('landscape');
  });

  await check('no page errors, and no passwords in the log', async () => {
    assert.deepEqual(errors, []);
    for (const secret of [NVR_PASSWORD, encodeURIComponent(NVR_PASSWORD), 'p%40ss', APP_PASSWORD]) {
      assert.ok(!app.log.includes(secret), 'the app log contains a password');
    }
  });

  await check('stops cleanly', async () => {
    await browser.close();
    const code = await new Promise((r) => { app.on('exit', r); app.kill('SIGTERM'); });
    assert.equal(code, 0, app.log);
  });
}

main()
  .then(() => console.log(`\nall ${results.length} checks passed`))
  .catch((e) => {
    console.error(`\nFAILED after "${results.at(-1)}"\n`, e);
    for (const p of running) console.error(`--- ${p.label} log\n${p.log.slice(-3000)}`);
    process.exitCode = 1;
  })
  .finally(() => {
    for (const p of running) kill(p);
    fs.rmSync(tmp, { recursive: true, force: true });
    setTimeout(() => process.exit(), 300);
  });

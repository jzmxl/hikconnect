# Fast Camera Viewer Implementation Plan

> **For agentic workers:** Implemented inline (superpowers:executing-plans).

**Goal:** A dark, fast camera viewer for a Hikvision NVR, installed as a Home Assistant app.

**Architecture:** A Go server supervises go2rtc over a unix socket, gates it behind a login,
caches stills, and serves a no-build vanilla JS page that plays WebRTC.

**Tech Stack:** Go standard library, go2rtc v1.11.0, ffmpeg, plain HTML/CSS/JS, Playwright for end-to-end.

**Spec:** `docs/superpowers/specs/2026-12-28-fast-camera-viewer-design.md`

## Global Constraints

- No Go module or npm dependencies in the app itself.
- go2rtc API only on a unix socket; no STUN servers; WebRTC media on port 8556 TCP and UDP.
- `app_password` is at least 8 characters, otherwise the server refuses to start.
- No real addresses, names or credentials in the repository.

## Review Focus

- NVR password containing `@`, `/`, `#` or `:` still connects (Task 1, end-to-end).
- NVR offline when the app starts, then returns: streams recover unaided (Task 5).
- Stream freezes without closing: the live dot goes and it reconnects (Task 5).
- Phone locked and reopened: streams restart (Task 5).
- Camera without a usable small stream: the tile says so, others unaffected (Task 5).

### Task 1: Settings and go2rtc config — `cameras/options.go`, `cameras/go2rtc.go`
- `LoadOptions(path string) (Options, error)` validates host, passwords, port, channels.
- `Go2rtcConfig(o Options, socket string) ([]byte, error)` emits JSON (valid YAML).
- [ ] Tests: escaping, default RTSP port, short password, no cameras, duplicate channel.

### Task 2: Login — `cameras/auth.go`
- `NewAuth(secret []byte, password string) *Auth`, `.Login(w, r)`, `.Require(http.Handler) http.Handler`
- [ ] Tests: wrong password 401; right password sets an HttpOnly, SameSite=Strict cookie; a new password invalidates old cookies; attempts are throttled.

### Task 3: Stills and API — `cameras/stills.go`, `cameras/server.go`, `cameras/main.go`
- `GET /api/cameras`, `GET /api/cameras/{id}/still` (`X-Still-Age` header), `POST /api/cameras/{id}/webrtc?quality=low|high`
- [ ] Tests against a fake go2rtc: everything needs login; unknown camera or quality is rejected; a failed refresh keeps the old still and its true age; the shape comes from the full-quality still.

### Task 4: Page — `cameras/web/*`
- `gestures.js` holds the pure zoom and swipe maths; `player.js` one stream; `app.js` the screens.
- [ ] Tests: `node --test` for the gesture maths.

### Task 5: End-to-end — `e2e/run.js`
- [ ] A second go2rtc acts as the NVR. Drive the real page in Chromium through every Review Focus line, and time the first frame.

### Task 6: Packaging — `cameras/config.yaml`, `cameras/Dockerfile`, `cameras/DOCS.md`, `README.md`
- [ ] Validate the config and build the image if a Docker daemon can run here. Document install, Tailscale and NVR settings.

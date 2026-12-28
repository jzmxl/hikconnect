# Cameras

A fast, dark replacement for Hik-Connect's live view. It runs on your Home Assistant box, talks
straight to a Hikvision NVR, and goes on your iPhone's home screen like an app.

It shows live view only. Keep Hik-Connect for recordings and motion alerts.

## Install

1. On GitHub, choose **Code**, then **Download ZIP**, and unzip it.
2. Copy the `cameras` folder into Home Assistant's `addons` share (the Samba share app shows it
   on your network).
3. In Home Assistant, go to **Settings → Apps → Install app**, open the **⋮** menu and choose
   **Check for updates**. **Cameras** appears under **Local apps**.
4. Install it. The first install builds the app on the box, so allow several minutes.
5. Fill in its **Configuration** tab and start it.

[cameras/DOCS.md](cameras/DOCS.md) covers settings, adding it to your iPhone, using it away
from home and making it faster. Home Assistant shows the same page on the app's
**Documentation** tab.

To update, replace the folder, check for updates again, and press **Update**. When changing the
code, raise `version` in `cameras/config.yaml`, or Home Assistant may reuse the old build.

## How it works

[go2rtc](https://github.com/AlexxIT/go2rtc) keeps every camera's small stream open and sends it to
the phone as WebRTC, without converting it. A small Go server handles the login, keeps recent
stills, and is the only thing that can talk to go2rtc.

## Tests

```sh
(cd cameras && go test -race ./...)
node --test cameras/webtest/*.test.mjs
node e2e/run.js    # simulated NVR and a real browser; needs ffmpeg, Playwright and go2rtc v1.11.0
```

# Cameras

Live view of your Hikvision cameras: quick to open, dark, and nothing else.

## Settings

| Setting | What to enter |
|---|---|
| NVR address | The NVR's address on your home network |
| NVR username and password | An NVR login that's allowed to see live view |
| Password for this app | A new password, at least 8 characters, to type once on each phone |
| Cameras | A name for each camera, and its channel number on the NVR |

Save, then start the app. **Log** says `ready on port 8480` when it's working. If a
setting is missing or wrong, the log says which one.

## On your iPhone

1. In Safari, open `http://<your Home Assistant box's address>:8480` and sign in.
2. Tap **Share**, then **Add to Home Screen**.

Tap a camera for full screen. Swipe sideways to change camera, swipe down to close, pinch
to zoom, and tap to hide the bar. A green dot means the picture is live. Otherwise you see the
last still and how old it is.

## Away from home

Use Tailscale, so nothing is opened to the internet.

1. In Home Assistant's app store, install **Tailscale**, start it, open its web page and sign in.
2. In its settings, add your home network under `advertise_routes`. If your addresses look
   like `192.168.1.x`, that's `192.168.1.0/24`. Restart it.
3. On Tailscale's [Machines page](https://console.tailscale.com/admin/machines), open the
   **…** menu next to Home Assistant, choose **Edit route settings** and approve the route.
   In the same menu, turn off key expiry so it doesn't sign itself out.
4. Install Tailscale on your iPhone, sign in with the same account, and turn it on.

The same home screen icon now works everywhere.

## Making it faster

In the NVR's own settings, under **Video** for each camera, set the **sub-stream** to:

- **Video encoding: H.264** (not H.265, and H.264+ off). This app doesn't convert video.
- **I-frame interval: the same number as the frame rate**, for example 25 at 25 fps. A phone
  can't show anything until the next I-frame, so this is most of the wait. The usual setting
  of 50 means up to 2 seconds.

Doing the same for the main stream makes full screen sharpen sooner.

## If something's wrong

- **"No picture" on every camera:** check the NVR address and login. RTSP must be on in the NVR.
- **One camera shows stills in the grid, but plays full screen:** its sub-stream is off.
- **Works at home but not away:** check Tailscale is on, and that the route is approved.
- **"Tap to play":** the iPhone is in Low Power Mode, which stops video starting by itself.

At home, the page and your password for this app travel over your own network without
encryption. Away from home, Tailscale encrypts everything.

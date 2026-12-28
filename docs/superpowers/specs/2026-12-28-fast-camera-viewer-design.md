# Fast camera viewer: design

**Why:** Hik-Connect takes ages to show live video and isn't dark. The owner wants to
glance at their cameras quickly, on an iPhone, at home and away.

**Goals**
- Something to look at immediately; live video in about a second at home.
- One home screen icon and one address that works at home and away.
- True black interface with nothing in it but the cameras.
- Never pass off an old picture as live.

**Not in this version:** recorded playback, motion alerts, sound, camera movement.
Hik-Connect stays installed for those.

**Anti-goals:** exposing the NVR to the internet; NVR credentials on the phone.

## Approaches

| | Trade-off |
|---|---|
| **Web app hosted on the Home Assistant box (chosen)** | No Mac, developer account or reinstalling. Needs a small server running at home. |
| Native iPhone app | Needs a Mac and $99/year, or weekly reinstalls. Video starts no faster. |
| Home Assistant dashboard | Least to build, but Home Assistant's own interface has to load first. |

The owner was shown all three with the first recommended, and said they watch both at
home and away.

## How it works

A Home Assistant app (a container on the host's network) runs two programs:

- **go2rtc** pulls RTSP from the NVR and sends it to the phone as WebRTC, without
  re-encoding. The small streams stay connected all the time, so a phone waits only for
  the next complete frame. Its control API can run commands, so it listens on a private
  socket and never on the network.
- **Our server** serves the page, checks the login, keeps a recent still of each camera,
  and passes on only two things to go2rtc: a still, and a WebRTC offer for a configured camera.

Away from home, Tailscale on the box shares the home network with the phone, so the same
address works. No ports are opened on the router.

## What the owner sees

- **Grid:** each camera's last still straight away, labelled with its age, replaced by live
  video marked with a green dot. A stalled stream loses its dot and reconnects.
- **Full screen:** tap a camera. The small stream carries over with no gap, then sharpens to
  the full-quality stream. Swipe sideways to change camera, swipe down to close, pinch to zoom.
- **Login:** one password, remembered on the phone. Changing it signs every phone out.
- **In the background:** streams stop, and restart when the app is reopened.

## Constraints

- NVR addresses follow Hikvision's scheme: channel 1 is `101` (full) and `102` (small).
- Small streams are often 640x480 even when the camera is 16:9, i.e. squashed. The server
  works out each camera's true shape from one full-quality still.
- Streams should be H.264. The app can't convert other formats.
- The NVR's address, names and passwords are app settings, never committed.

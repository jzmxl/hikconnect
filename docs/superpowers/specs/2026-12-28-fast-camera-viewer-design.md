# Fast camera viewer: design

**Why:** Hik-Connect takes ages to show live video and isn't dark. The owner wants to
glance at their cameras quickly, on an iPhone, at home and away.

**What they asked for:** an IPA to sideload.

**Goals**
- Something to look at immediately, and live video soon after.
- True black interface with nothing in it but the cameras.
- Never pass off an old picture as live.

**Not in this version:** motion alerts, sound, camera movement.
Hik-Connect stays installed for those.

## Approaches

| | Trade-off |
|---|---|
| **Native app that talks to the NVR (chosen)** | Nothing to install at home, and plays H.265. The NVR login is on the phone, in its Keychain. |
| Native wrapper around a web page | Less code, but needs a server at home to convert the video. |
| Web app hosted at home | Built first, in commit 071b81f. It isn't an IPA, so it was replaced. |

## How it works

- `ios/Core` holds the RTSP conversation and rebuilds pictures from packets. It does no
  networking itself, so it's tested on Linux.
- `ios/App` connects it to the network, decodes with VideoToolbox, and shows the result.
- `ios/fakenvr` imitates a Hikvision NVR for tests, including its login and lockout.
- GitHub Actions builds the unsigned IPA. No Mac is needed.

## Decisions

- **Small streams in the grid, full quality in full screen.** The grid's stream carries on
  underneath until the full-quality one has a picture.
- **Whole pictures on request.** Video can only begin at a keyframe, which may be seconds away,
  so the app asks the NVR for one through ISAPI. If the NVR won't, it waits as usual.
- **A wrong password is tried once.** Hikvision NVRs lock out an address after a few failures,
  so a rejected login pauses everything until it's re-entered.
- **Live means pictures are arriving.** After 3 seconds without one, the dot goes and the
  picture's age shows. After 8 the app reconnects.
- **True shape.** Small streams are often squashed to 4:3, so the shape comes from the
  full-quality stream.
- **Playback** opens a new RTSP connection for each jump (`/Streaming/tracks/…?starttime=`), which
  works on more recorders than seeking within one. While the timeline is dragged, one connection at
  a time fetches one picture. The list of footage comes from ISAPI; if the NVR won't give it,
  playback is tried anyway.
- **Recorder time is read as wall-clock time.** Many Hikvision recorders label local time as UTC, so
  offsets are ignored and "now" comes from the NVR's own clock. A recorder that really uses UTC
  would be an hour out in summer.
- **Recording** writes the compressed video to an MP4 as it arrives, so it costs no quality and
  little battery. Video since the last keyframe is kept in memory, so a recording starts at once.
- **Motion** comes from a second footage search with the `/motion` descriptor from Hikvision's guide.
  If the reply covers nearly all the footage, the NVR has ignored the filter and nothing is marked.
- **Look:** the pictures are the design. They sit edge to edge like a wall of monitors, colour is
  kept to the controls, and a picture that isn't live loses its colour. Every theme is dark, whatever
  accent it's given. Controls over the pictures are Liquid Glass; the pictures themselves never are.
- **Away from home** needs a VPN into the home network, such as Tailscale. The app never asks for the NVR
  to be opened to the internet.

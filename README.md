# Cameras

A fast, dark iPhone app for watching a Hikvision NVR live. It talks straight to the NVR, not
through Hikvision's servers. Reolink NVRs in other houses can sit underneath, and so can the cameras
on an EZVIZ account.

It shows live video and plays back what the NVRs recorded. It sends no alerts itself, but
[Home Assistant can](#alerts), and tapping one opens the camera here.

## Get the IPA

Every change under `ios/` builds one. On GitHub, open **Actions → iPhone app**, choose the
latest run, and download **Cameras-ipa** at the bottom. Unzip it to get `Cameras.ipa`.

The IPA is unsigned. Install it with a sideloading tool such as AltStore, SideStore or
Sideloadly, which signs it with your Apple ID. With a free Apple ID it has to be refreshed every
7 days. It needs iOS 17 or later.

## Set it up

1. Connect the phone to your home Wi-Fi and open the app.
2. Enter the NVR's address and an NVR login (not your Hik-Connect account).
3. Allow access to your local network when the iPhone asks.

The app finds the cameras and their names. Tap one for full screen, swipe sideways to change
camera or tap one in the strip, pinch or double-tap to zoom, and swipe down to close. A green dot
means live; otherwise the picture is grey and says how old it is. The button at the top switches
between large and small pictures. Rename, reorder or hide cameras in Settings.

## Add a Reolink NVR

You can add as many as you like. In **Settings → Add a recorder**, choose Reolink and enter:

- its UID, which the Reolink app shows in the NVR's settings under Device Info
- the NVR's own username and password, not a Reolink account

Nothing has to be installed at the other house. Reolink's servers introduce the phone to the NVR,
as they do for the Reolink app, and pass the video on if the two can't connect directly. **UID**
must be on in the NVR's network settings. If something doesn't work, **Copy connection details**, also in Settings, says how far it
got, without the UID, addresses or password.

Reolink doesn't publish how this works, so an update of theirs could break it.

## Add EZVIZ cameras

In **Settings → Add a recorder**, choose EZVIZ and enter the email address or phone number and the
password you use in the EZVIZ app. EZVIZ may send a code to check it's you. All the account's cameras
then appear, wherever they are.

If a camera's video encryption is on, the app needs its verification code. It asks EZVIZ first. If
EZVIZ won't say, enter the code from the camera's label, usually 6 capital letters. **Settings →
Verification codes** changes them later.

Battery cameras and doorbells stay asleep until you tap them, to spare the battery. Playback shows
what's on the camera's memory card, not in EZVIZ's paid cloud storage. Talking through these cameras,
and new pictures for widgets while the app is closed, aren't there yet.

EZVIZ doesn't publish how this works either, and it hasn't been tried with every model.

## Arrange the cameras

Hold a camera, then drag it where you want it. With several recorders, the **…** menu at the top shows
the cameras **By recorder**, or **All together** side by side in any order you like. Each keeps its
own arrangement.

**Show one after another**, in the same menu, goes through the cameras full screen, ten seconds each.
Tap the picture, then the pause button, to stay on one.

## Listen

In full screen, the speaker button plays what the camera hears. It shows only if the camera has a
microphone and sends sound with its main stream. On a Hikvision NVR that's **Stream type: Video & Audio**
in the camera's video settings, with the audio encoding set to G.711 or AAC. Sound is live only, and
isn't in recordings.

## Talk

If a camera has a speaker the app can use, a microphone button appears beside the record button. Hold it while
you talk. It says **Connecting** until the camera is ready, but nothing you say meanwhile is lost. When you
let go, the camera's sound comes on so you can hear the answer.

There's no button if the camera has no speaker, or the recorder doesn't offer it to other apps. A Hikvision NVR
has to say which camera each speaker belongs to, because it may have one of its own. A Reolink camera joined to
a Hikvision NVR usually can't be talked through there, but it can if you also add the camera itself as a
Reolink recorder, with its own UID and password.

## Look back

In full screen, drag the timeline at the bottom to the right to go back. Lighter stretches have
footage, and bright ones have motion, if the NVR can tell them apart. Double-tap the
timeline for a closer look and triple-tap it to zoom out again, or tap twice and slide with the second: down goes in,
up goes out. **Settings → Playback bar** turns each of them off. Pinching and the magnifying glass always work.
Playing an event zooms in on it, whether you choose it from a list, from the main screen or on the timeline
itself. Tap the day to jump further. The buttons beside play go to the motion before
and after. **Go live** returns to now, and from live, the **30** button replays the last half
minute. Swiping to another camera shows the same moment there.

**Settings → Playback bar → Slider style** changes how it looks: the metal drum, with or without glass on top, the TV
remote's dial, a lens, Liquid Glass, a pulse, a filmstrip, a ribbon, pills, badges, the sky, a sound wave, or as it was at
first. The buttons under it change to go with it. Taller bars on the pulse and the wave are where something moved, but
the recorder doesn't say how much. The filmstrip's pictures come from what you play and, with a Hikvision NVR, from
the recorder itself, one by one once it rests.

**Motion** lists everything that moved in a day. For Reolink cameras you can show only some kinds: any motion,
people, vehicles and animals, and for cameras that can tell, line crossing, zone intrusion, zone loitering,
forgotten objects and object removal. Choose as many as you like. Line crossings and zones are found first
and have rows of their own, in bold, so they aren't lost among passing cars. The rest fills in from the latest back. The timeline's marks, the buttons to the motion
before and after, and **Skip to motion** then go by the same kinds, until you leave the camera. The last five only
happen if their lines and zones have been set up in Reolink's app.

The **1×** button beside **Go live** plays at half, twice or four times the speed. Some NVRs won't send
recordings any faster, and then the app says how fast it's really going. **Skip to motion**, in the same
menu, goes from one motion straight to the next, so a day takes minutes.

Reolink recordings play in full quality, and in small pictures while you drag the timeline or if the
connection is too slow.

### Save or send a visit

While someone's visit plays back, **Save or send** gets a video of just that visit, in full quality and without
sound. Send it with any app, such as WhatsApp, or save it to Photos. The same button is beside each one in the
**Motion** list. The first ten minutes are kept if it was longer.

### Several cameras at the same moment

**With other cameras**, while looking back, plays up to four cameras in step, whichever recorders they're on, so
you can follow someone from one to the next. Choose them at the bottom; the app remembers which you had with
each camera. The timeline moves them all, and has everything that moved on any of them. A camera's edge lights
up while something moves there. Tap a picture to go on with that camera alone.

Recorders' clocks needn't agree: the app allows for how far each is out. Footage from before a clock was
corrected will still be out by that much. Some recorders play only a few cameras at once, and those that don't
fit say so.

## Keep watching

The button with a small picture in it, in full screen, floats the camera over your other apps. Drag it
about, pinch it larger, or tap its corner to come back. It turns grey if the picture stops being live.

## Frigate

If [Frigate](https://frigate.video) watches one of your cameras too, open **Settings → Frigate**, type the address
you open it with at home, such as `192.168.1.60:5000`, and choose the camera. That camera then shows who and what
Frigate recognised, instead of plain motion:

- its picture on the main screen says when someone last came, or that they're there now
- in full screen, a row of faces goes above the timeline; tap one to play what happened
- the **Motion** button says **Events** instead, and its list has their pictures, where they went and how long they stayed
- the timeline's marks, the buttons to the event before and after, and **Skip to events** all go by it

The video still comes from your NVR. If Frigate can't be reached, or has nothing for a day, the NVR's own motion is
shown. Your other cameras aren't affected. A Frigate that asks for a login works too, except over `https` with a
certificate it made itself. Away from home it's reached through Tailscale or your VPN, like the NVR.

## Alerts

If Home Assistant can tell that someone's there, say through Frigate or a camera's own person sensor,
it can alert the phone and open the right camera at the right moment:

```yaml
triggers:
  - trigger: state
    entity_id: binary_sensor.front_door_person
    to: "on"
actions:
  - action: notify.mobile_app_my_iphone
    data:
      title: Someone's at the front door
      message: "{{ now().strftime('%H:%M') }}"
      data:
        entity_id: camera.front_door # its picture
        url: "cameras-viewer://camera/1?at={{ (as_timestamp(now()) - 5) | int }}"
        actions:
          - action: URI
            title: Watch live
            uri: cameras-viewer://camera/1
```

The number is the camera's channel on the first NVR you added. Its name in the app works too, with
`%20` for each space. Leave out `?at=` to open it live.

## Widgets and shortcuts

Hold a finger on the Home Screen, tap **Edit → Add Widget** and choose Cameras. One widget shows one
camera and the other shows several. Tap a picture to watch it live. The pictures aren't live: each says
when it was taken. The phone fetches new ones about every half hour, when you leave the app, and when
you tap the round arrow. There are Lock Screen ones too, which open a camera. To choose cameras, hold
the widget and tap **Edit Widget**.

If the sideloading tool asks about app extensions, **keep** them, because the widgets are one. They
also need storage they share with the app. AltStore sets that up. If another tool doesn't, the
widgets only open the app, and Settings says so.

Hold the app's icon to go straight to a camera, or ask Siri to “open” a camera “in Cameras”.

## Keep something

The red button records, live or in playback, and the camera button takes a photo. Both go to the
Photos app in the camera's own quality, dated when they happened, without sound. A live recording
starts a moment before you press the button. Changing camera, moving the timeline or leaving the app ends and
saves a recording. If you don't allow Photos, they go to the Files app, under **Cameras**.

## Make it yours

There are four looks in Settings. **Bold** has rounded pictures and a larger first camera. **Glow** is the same,
with a background lit by what the cameras see. **Simple** is pictures edge to edge and nothing else. The
controls are Liquid Glass in all of them, on iOS 26 or later.

**Monitor** is a guard's desk: two across, with the number, name and time written on each.

Settings has twelve dark themes, and one made from any colour you choose. The
app icon can match. Under **Colour**, choose any accent for the buttons, and **Hint of colour** puts a little,
more or a lot of it in the glass and the background too. Widgets follow. Under **People**, choose the colour that marks
people on the timeline and wherever else they're named. **Main screen** can leave out Frigate's latest event at the
top, and the row of houses at the bottom.

## Keep it private

**Ask for Face ID** in Settings locks the app each time you leave it. Widgets then show no pictures.

## Everything else you can change

**Settings → Ready-made setups** changes everything at once: Control room, TV remote, Clear glass and others. Save your
own there, and send one to someone else as text. It has no cameras, addresses or passwords in it.

**Settings → Make it yours** has the rest:

- **Buttons:** solid, glass, metal, backlit or outline, or whatever matches the slider. Any that aren't used can be hidden.
- **Camera wall:** corners, gaps, edges, shape, how many across, how names are written, the words at the top.
- **Lettering and clock**, and a colour for each kind of event.
- **Watching and playback:** when the controls hide, what a double tap does, how far the buttons skip, how the ticks feel.
- **Each camera's picture:** brightness, contrast and colour, mirrored or upside down. Recordings stay as they are.

## More than watching

The **…** menu on the main screen has:

- **Events on every camera**, by day, camera and kind. EZVIZ cameras aren't in it, as they can't say what moved.
- **Saved moments**, kept with the star while a recording plays. They last as long as the recorder keeps the footage.
- **Bedside**, a dim clock with one camera under it.
- **Camera health:** pictures a second, breaks in the connection, and how much of today was recorded.

After half an hour away, the main screen says how much happened meanwhile. The button on it chooses which cameras
count, or turns it off. In a camera's list of events, **Time-lapse**
makes a short film of the day. That's only for Hikvision, which can be asked for single pictures.

## Away from home

The phone needs a private route home. With Tailscale and Home Assistant:

1. In Home Assistant's app store, install **Tailscale**, start it, open its web page and sign in.
2. In its settings, add your home network under `advertise_routes`. If your addresses look like
   `192.168.1.x`, that's `192.168.1.0/24`. Restart it.
3. On Tailscale's [Machines page](https://console.tailscale.com/admin/machines), open the **…** menu
   next to Home Assistant, choose **Edit route settings** and approve the route.
4. In this app, open **Settings → Tailscale**, turn it on and sign in with the same account. It says whether it
   reaches your NVR, even while you're at home.

The app then has its own way home, so the Tailscale app and its VPN can stay off. At home it connects straight to the
NVR and Tailscale never starts. Away, it starts with the app and stops as soon as you leave it, so it uses no battery
in between (a floating picture keeps it going). Only this app's connections use it. Widgets can't, so away from home they only update while a
VPN is on. A VPN still works too, if you'd rather use one.

Tailscale asks you to sign in again every 180 days, unless you turn off key expiry for this phone on its Machines page.

## Making it faster

For each camera, in the NVR's video settings, set the sub-stream's **I-frame interval** to the same
number as its frame rate, for example 25 at 25 fps. Video can only begin at an I-frame. The app
asks the NVR to send one at once, but not every model does.

## Working on it

```sh
cd ios
swift test                    # the streaming engine; works on Linux too
tailnet/build.sh iphoneos     # the built-in Tailscale, on a Mac with Go; iphonesimulator for the simulator
xcodegen                      # makes Cameras.xcodeproj, on a Mac
```

`ios/tailnet` is Tailscale's own library with a few functions for Swift. `tailnet/build.sh test` tries it against a
pretend account, and works on Linux too.

`ios/fakenvr` imitates an NVR (`go run . -rtsp :8554 -http :8080`, login `admin` / `p@ss/w#rd:1`).
It also imitates Reolink's servers with recorders behind them, on UDP port 9999. Their UIDs are
`95270000FAKE0001` to `95270000FAKE0007`, each reached differently (see `reolink.go`).

It imitates EZVIZ too: its web address on the same port as the NVR's, and its relay on TCP port 8666.
`ezviz.go` says which accounts and cameras there are.

## Credits

What's known here about Reolink's protocol comes from two MIT-licensed projects:
[nodelink-js](https://www.npmjs.com/package/@apocaliss92/nodelink-js), copyright (c) 2026
apocaliss92, and [reolink_aio](https://github.com/starkillerOG/reolink_aio), copyright (c) 2023
starkillerOG. Their licence is the [MIT licence](https://opensource.org/license/mit).

What's known about EZVIZ's comes from [pyEzvizApi](https://github.com/RenierM26/pyEzvizApi), which is
under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0).

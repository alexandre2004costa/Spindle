# Spindle

A menu-bar turntable for macOS 14+. A 3D record player in a cosy room spins along with whatever is
playing in **Spotify**, **Apple Music** or **Navidrome**, with the album art on the label and sleeve.

## Install

Open **Terminal** and paste:

```sh
curl -fsSL https://raw.githubusercontent.com/alexandre2004costa/Spindle/main/install.sh | bash
```

It downloads Spindle, builds it on your Mac and puts it in Applications. If Apple's free command line
tools are missing, it opens their installer first: let that finish, then run the command again.
Run it again any time to update.

## Build & run

```sh
./build.sh            # → build/Spindle.app
open build/Spindle.app
```

Only the Swift command-line tools are needed (no Xcode). On first launch macOS asks for permission
to control Spotify / Music: allow it (System Settings → Privacy & Security → Automation).
Builds are ad-hoc signed, so macOS may ask again after a rebuild.

## Navidrome
Menu bar → **Navidrome…** → enter the server address, username and password → **Test & Save**.
Spindle asks the server every 3 seconds what you're playing (Subsonic `getNowPlaying`), so it works
with Navidrome's web player and any Subsonic app. Navidrome 0.58+ also reports play/pause and the
exact position; older versions only give the track, so the position is estimated. Playback
controls aren't available for Navidrome, because the API has no way to control the player.
The password is stored in the macOS Keychain.

Diagnose a connection from the terminal: `build/Spindle.app/Contents/MacOS/Spindle --navidrome-test <server> <user> <password>`

## Rooms (menu bar → Scene)
- **Real Fireplace (Video)** / **Real Rainy Window (Video)**: the 3D table, turntable and controls in
  front of real looping footage. The turntable is lit by the video (the real flames flicker on it).
  Footage from Pexels, see `Support/Footage/CREDITS.txt`.
- **Fireside Room (3D)** / **Rainy Day Room (3D)**: fully 3D rooms (stone fireplace; or a big window
  with rain falling, drops and trickles on the glass).
- **Custom Photo or Video…**: your own photo or video becomes the room behind the turntable.
- **Photo scenes** (*Photo: …*): a photo of a real turntable brought to life: the record label spins
  with the current album art, the album sleeve in the photo shows the current cover with title and
  artist, previous / play-pause / next buttons are added to the turntable, the knob gets a lit volume
  scale (click, drag or scroll it), clicking the record plays/pauses and clicking the sleeve skips.
  Each lives in `~/Library/Application Support/Spindle/Photo Scenes/<name>/` as the photo plus a
  `scene.json` with the positions (in photo pixels) of the record, label, spindle, knob, volume ring,
  buttons and sleeve.
  These stay on your Mac (they aren't included in the DMG).

## In the room
- Buttons on the turntable: previous, play/pause, next; click the record to play/pause.
  They also animate when you use the keyboard's media keys.
- **Volume knob** (front-right) controls your Mac's volume: click its right/left side for ±10%,
  drag up/down, or scroll over it. The ring of lights follows the volume keys too.
- The song title and artist are printed on the album sleeve; recently played sleeves are stacked on
  the table (**Show Recently Played**).
- **Show Song Info Box** toggles the floating song card with progress and controls.

## Camera & quality (menu bar → Camera / Quality)
- Camera distance: Wide / Medium / Close-up. Angle: Front / From Above / From the Side.
- **Move the camera yourself**: drag in the room to turn around the turntable (left/right) or look
  from higher/lower (up/down), scroll to zoom, double-click to return to the menu's angle. In wallpaper
  or click-through mode use **Camera → Adjust Camera…** first, then **Done**. The view is remembered.
  **Camera → Reset Camera** puts it back to the original wide, front view.
- Background blur: Off / Light / Medium / Strong. Effects: Glow, Vignette, Film Grain.
- Performance: Battery Saver (20 fps) / Balanced (30 fps) / High Quality (60 fps).

## As your desktop wallpaper
Menu bar → **Window → Wallpaper (Full Screen, Behind Icons)**. Spindle fills the screen behind your
desktop icons; clicks go through to the desktop, and the turntable's buttons and knob still work
(Spindle notices clicks on bare desktop and checks whether they hit a control). If clicking the
wallpaper makes your windows slide away, set System Settings → Desktop & Dock → *Click wallpaper to
reveal desktop* to *Only in Stage Manager*. Other window modes: Normal, Always on Top, Pinned to Desktop.

**No flash of the old wallpaper:** in wallpaper mode Spindle also sets the real macOS desktop
picture to a still of the scene (refreshed when the song or scene changes, and every 90 s), so when
macOS briefly shows the desktop picture while switching Spaces you see the same room. Your own
wallpaper is saved and put back when you leave wallpaper mode or quit Spindle.

**Battery:** Spindle stops animating (and pauses background videos) whenever it can't be seen —
other windows fully covering it, another full-screen app or Space, display asleep or screen locked —
and picks up again within a second when it's visible.

## Settings

Everything is in **Settings…** (menu bar icon › Settings…, or ⌘, while Spindle is in front), in six tabs:
**Room** (pictures of every room, photo scenes, your own photo/video), **Camera** (distance, angle
presets, turn/height/zoom sliders, reset, adjust with the mouse), **Quality** (blur, effects, frame
rate), **Atmosphere** (react to music with a live level meter, time of day, real weather with its
status), **Window** (placement, click-through, what's shown in the room, open at login) and **Music**
(what's playing, Navidrome connection). The menu bar menu keeps the quick things: now playing,
play/pause/skip, switching rooms and Adjust Camera.

## Atmosphere

- **Changing records**: when the song changes, the tonearm lifts and parks, the record goes up and
  into its sleeve, the new sleeve slides in, its record comes out and settles on the platter, and the
  arm drops back on. (Photo scenes fade the label and sleeve over to the new album.)
- **React to Music** (*Atmosphere* menu, off by default): the fire pulses with the bass and a row of
  level LEDs on the front of the turntable follows the loudness. Uses a Core Audio process tap
  (macOS 14.2+); macOS asks once for permission to capture audio. Nothing is recorded or stored.
- **Follow Time of Day** (on by default): the 3D rooms are brighter by day and darker and cosier
  at night (dark window and warmer lamp in the rainy room).
- **Match Real Weather** (off by default): shows the rainy version of your room (video or 3D) while
  it's raining, drizzling, snowing or stormy where you are, the fire version otherwise. macOS asks
  once for your location; it's rounded to ~1 km and sent to [Open-Meteo](https://open-meteo.com)
  every 15 minutes.

## How it works
- `NowPlaying.swift`: polls the players via AppleScript once a second, and immediately on their
  playback notifications. Artwork comes from Spotify's artwork URL, from Music's embedded
  artwork, or, as a fallback, from the public iTunes Search API.
- `Fireside3D.swift`: the SceneKit room, turntable, controls, camera and footage backdrop;
  `Textures.swift`: procedural textures; `SystemVolume.swift`: the Mac's output volume.
- `AppDelegate.swift`: menu bar item and window modes.

Debug helper: `Spindle --snapshot3d out.png [wide|medium|close] [front|above|side] [blur=off|light|medium|strong] [rainy|footage=<file>]`
renders the room offscreen.

## Sharing with friends
Run `./package.sh` to create `dist/Spindle.dmg` (works on Apple silicon and Intel Macs, macOS 14+).
The app isn't signed with a paid Apple Developer ID, so on first open your friends must click
**Open Anyway** in System Settings → Privacy & Security. Instructions are included in the DMG.

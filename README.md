<p align="center">
  <img src="docs/banner.png" alt="Clipback – save the last seconds of your Mac screen, with sound, in one keystroke" width="100%">
</p>

# Clipback

**Clipback is an instant-replay recorder for macOS.** It sits in your menu bar and keeps
the last 15 seconds to 5 minutes of your screen in memory, Mac sound included. When
something cool happens, press **⌃⇧C** and those seconds are saved as an `.mp4`.

There is no recording to start or stop and nothing to trim afterwards. The clip already exists.

## Features

- **Instant replay.** One shortcut saves the last 15 s, 30 s, 1 min … up to 5 min.
- **Display or single app.** Records your main display by default, or switch to a specific
  monitor or a single application so notifications and other windows stay out of the clip.
- **Mac sound & optional microphone.** Games, videos and calls end up in the clip by default. Turn on microphone recording in Settings whenever you want your voice mixed in too.
- **Light on your Mac.** Frames go straight to the Apple Silicon video encoder and stay in RAM.
  Nothing is written to disk until you save. About 3 % CPU on an M4 at 1080p60.
- **Fast saving.** A clip is written in well under a second, without re-encoding the video.
- **Clips window.** All your clips as thumbnails with a built-in player and instant full
  screen (Esc to leave). Drag a clip straight into Discord, Messages or Finder, or copy,
  share or trash it.
- **Nothing gets lost.** Clipback remembers every clip it saved, so changing the save folder
  doesn't hide older clips.
- **Your settings.** Display or single app, which monitor or microphone to use, save folder, resolution (720p to full Retina),
  30 or 60 fps, quality, H.264 or HEVC, clip length, shortcut, the sound played when a
  clip is saved (or none), launch at login.
- **Safe shortcuts.** Clipback checks your Mac's own keyboard shortcuts and never takes one
  that macOS uses.
- **100 % local recordings.** No account, no telemetry, no upload. Clips stay on your Mac.
  An optional update check queries GitHub by this repository's permanent numeric ID (never by
  username, so a future rename can't be hijacked) and only notifies you — turn it off anytime
  in Settings.

<p align="center">
  <img src="docs/settings.png" alt="Clipback settings window" width="760">
</p>

## Requirements

- macOS 15 Sequoia or later
- Apple Silicon recommended
- Xcode Command Line Tools to build (`xcode-select --install`). Full Xcode isn't needed.

## Install

```bash
git clone https://github.com/ambilux/clipback.git
cd clipback
./build.sh
```

`build.sh` compiles the app and installs it as `/Applications/Clipback.app`.
Use `./build.sh --no-install` to only build into `build/`.

On first launch macOS asks for **Screen & System Audio Recording** permission. Allow it,
then let macOS quit and reopen Clipback. If you turn on microphone recording in Settings,
macOS will also ask for **Microphone** permission.

> The app is ad-hoc signed. macOS treats every rebuild as a new app, so you'll be asked for
> the permission again after each build.

## Use

| | |
|---|---|
| **⌃⇧C** | Save the last seconds as a clip (changeable in Settings) |
| Menu bar icon | Recent clips, pause or resume, Clips window, Settings |
| **Show All Clips…** | Thumbnail grid with player. Double-click opens a clip in QuickTime Player |
| **Settings…** | Display or single app, clip length, resolution, fps, quality, format, Mac sound, microphone, folder, shortcut, save sound |

Clips are named like `Clip 2026-01-31 at 18.42.07.mp4` and go to `~/Movies/Clipback`
by default.

### About the purple icon in the menu bar

While Clipback records, macOS shows its purple screen-recording indicator. This is a
macOS privacy feature that appears for every app that records the screen (OBS, Zoom,
Discord, …). Apps can't hide it, and Clipback doesn't try to. If you don't want it, use
**Pause Recording** in the Clipback menu. The indicator goes away until you resume.

### Troubleshooting

Clipback keeps a small local log at `~/Library/Logs/Clipback.log` (never sent anywhere).
For every saved clip it records how many video frames and sound buffers went in and how
loud the sound was. That tells you right away whether macOS delivered any sound.

## How it works

1. **ScreenCaptureKit** captures the chosen display (or a single application's windows),
   system audio, and optionally your microphone.
2. Each frame goes to the hardware **H.264/HEVC encoder** (VideoToolbox).
3. Encoded frames sit in a ring buffer in RAM. Older ones are dropped, always cutting at a
   keyframe so the oldest part stays playable.
4. On save, the buffered video is copied into an `.mp4` as-is. macOS only delivers sound
   while something is playing, so Clipback rebuilds one gap-free audio track with silence
   in between (mixing and resampling the microphone if enabled) and encodes it to AAC.
   Picture and sound stay in sync.

## Project layout

```
Sources/
  ClipbackApp.swift     menu bar UI, settings window
  LibraryView.swift     Clips window: thumbnails, player
  AppModel.swift        app state, settings, saving, clip history
  Log.swift             local log file
  ReplayRecorder.swift  capture, encoder, ring buffer
  ClipWriter.swift      writes a buffer snapshot to .mp4
  HotKey.swift          global shortcut + check against macOS shortcuts
  Logo.swift            the logo, shared by app icon and menu bar icon
  UpdateChecker.swift   optional GitHub update check via immutable repository ID
Resources/              Info.plist, AppIcon.icns
Tests/WriterTest.swift  offline test for the clip writer
scripts/                icon, banner and screenshot tooling
docs/                   README images
```

## Development

**Test the clip writer** (no screen recording permission needed). It encodes synthetic
video plus a tone between 1 s and 2 s and writes H.264 and HEVC clips:

```bash
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos15.0 \
  Sources/ReplayRecorder.swift Sources/ClipWriter.swift Sources/Log.swift Tests/WriterTest.swift \
  -o build/WriterTest \
  && build/WriterTest build
```

Expected: every clip is exactly 4.0 s. `gap.mp4` and `hevc.mp4` have the tone at 1–2 s
and silence elsewhere, `mixed.mp4` mixes a 48 kHz tone at 1–2 s with a resampled 44.1 kHz
mono mic tone at 2–3 s, `miconly.mp4` has only the mic tone at 2–3 s, `silent.mp4` has a
silent track, and `noaudio.mp4` has no audio track.

**App icon** (drawn from `Sources/Logo.swift`):

```bash
swiftc -parse-as-library scripts/make-icon.swift Sources/Logo.swift -o build/make-icon \
  && build/make-icon build/AppIcon.iconset \
  && iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
```

**README images.** Settings are rendered with default values, then all metadata is removed:

```bash
swiftc -parse-as-library scripts/make-banner.swift -o build/make-banner \
  && build/make-banner build/AppIcon.iconset/icon_512x512@2x.png docs/banner.png
build/Clipback.app/Contents/MacOS/Clipback --snapshot-settings docs/settings.png dark demo
python3 scripts/strip-png-metadata.py docs/*.png
```

## Ideas

- Separate audio tracks for Mac sound and microphone
- Trim editor in the Clips window
- Custom shortcut recorder

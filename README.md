<p align="center">
  <img src="docs/thunderdisplay/icon.png" width="128" height="128" alt="ThunderDisplay app icon: two screens joined by a cable">
</p>

<h1 align="center">ThunderDisplay</h1>

<p align="center"><strong>Use a second Mac as if it were another desktop on your first one.</strong><br>
One Thunderbolt cable, one display, one keyboard and mouse. Swipe to switch.</p>

<p align="center">Two Apple silicon Macs · macOS 15 or later · <a href="#set-up">Build from source</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/thunderdisplay/hero-dark.webp">
  <img src="docs/thunderdisplay/hero-light.webp" alt="Illustration of a monitor halfway through a swipe between two desktops: this Mac's on the left, and the other Mac's on the right with a MacBook Pro tab at the top">
</picture>

<p align="center"><sub>Illustration. The MacBook Pro tab is drawn by the app.</sub></p>

## What it does

ThunderDisplay shows one Mac's desktop full screen on another, over a cable plugged straight into both. Your mouse and keyboard control whichever desktop you're looking at.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/thunderdisplay/diagram-dark.webp">
  <img src="docs/thunderdisplay/diagram-light.webp" alt="Diagram of two Macs joined by a Thunderbolt cable. The other Mac runs ThunderDisplay Host and sends its desktop at up to 120 frames a second. Your Mac runs ThunderDisplay and sends back your mouse and keyboard.">
</picture>

- **Feels like a desktop.** It has its own Space, so you swipe or press ⌃← and ⌃→ to reach it.
- **Sharp.** It can stream at the full size your Mac draws its own desktop, so text is scaled once, not twice.
- **Fast.** Up to 120 frames a second. See [what to expect](#speed).
- **No pointer delay from the stream.** Your Mac draws the pointer itself.
- **Stays on the cable.** It uses only the Thunderbolt connection, never Wi-Fi.

## Set up

There is no download yet, so you build it on each Mac. You need:

- Two Apple silicon Macs with macOS 15 or later
- A Thunderbolt cable plugged **directly into both**, not through a dock or display
- The Xcode command line tools on both (`xcode-select --install`)

**1. Get the code on both Macs**

```sh
git clone https://github.com/mkandan/ThunderDisplay.git
cd ThunderDisplay/ThunderDisplay
```

**2. Make a pairing key on one Mac**

```sh
mkdir -p -m 700 ~/Library/Application\ Support/ThunderDisplay
(umask 077; head -c 32 /dev/urandom > ~/Library/Application\ Support/ThunderDisplay/pairing.key)
```

Copy `pairing.key` to the same folder on the other Mac. Keep it private: anyone with the key and a cable to your Mac can control it.

**3. On the Mac you want to see,** build and open the host:

```sh
./build.sh host
open "build/ThunderDisplay Host.app"
```

Allow **Screen Recording** and **Accessibility** when macOS asks.

**4. On the Mac with your display,** build and open the viewer:

```sh
./build.sh client
open build/ThunderDisplay.app
```

It finds the other Mac and goes full screen. Allow **Accessibility** here too if you want ⌘Tab and ⌘Space to reach the other Mac.

| Press | To |
| --- | --- |
| ⌃← or ⌃→ | Switch desktops |
| ⌃⌥⌘ , | Open Settings |
| ⌃⌥⌘ F | Toggle full screen |
| ⌃⌥⌘ Q | Quit |

<details>
<summary>It doesn't connect</summary>

- **"Looking for the other Mac on the Thunderbolt cable…"** Check that the host app is open, and that **Thunderbolt Bridge** is connected in System Settings → Network on both Macs. A USB-C charging cable won't work.
- **"Pairing key missing"** or **"Pairing keys don't match".** Both Macs need the same `pairing.key` file. Reopen the host app after changing it.
- **macOS asks for permission again after a rebuild.** This happens if you have no Apple signing certificate.

Both apps write to `~/Library/Logs/ThunderDisplay.log`.

</details>

## Features

### Always know which Mac you're on

A small tab names the other Mac. You can also turn on a card that appears as you arrive, or a corner tag with the frame rate. In Mission Control, the name fills the desktop's preview.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/thunderdisplay/markers-dark.webp">
  <img src="docs/thunderdisplay/markers-light.webp" alt="Four markers on an invented desktop: a name tab at the top, an arrival card in the middle, a corner tag with the frame rate, and a large name for Mission Control">
</picture>

<p align="center"><sub>The app's own markers over an invented desktop. The frame rate is an example.</sub></p>

### Every screen's brightness in one menu

The menu bar icon on either Mac has a slider for every built-in and external screen on both. The slider marked **STREAM** darkens only the streamed picture. You can also link the screen you're watching to the other Mac's built-in one.

<p align="center">
  <img src="docs/thunderdisplay/brightness-menu.webp" width="760" alt="The brightness menu in light and dark, with sliders for a MacBook Air's built-in, external and streamed screens and a MacBook Pro's built-in screen">
</p>

<p align="center"><sub>The app's sliders with example screens. External monitors need <a href="https://github.com/waydabber/BetterDisplay">BetterDisplay</a> running on the Mac they're plugged into.</sub></p>

### Choose sharper or smoother

Settings controls the markers, the size of the desktop, and whether to favour sharp text or smooth motion.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/thunderdisplay/settings-dark.webp">
    <img src="docs/thunderdisplay/settings-light.webp" width="400" alt="ThunderDisplay Settings, with sections for markers, desktop size, brightness and keyboard">
  </picture>
</p>

## Known limits

### Speed

120 frames a second is the ceiling, not a promise. On an M1 Pro:

- **At 5120×2160,** the video encoder alone held 120. A real desktop in motion reached about 115 while the same Mac was also training a model.
- **At 6400×2700,** the encoder alone only just held 120 while training a model. Expect fewer on a busy desktop; on-screen speed at this size hasn't been measured.

If motion isn't smooth, turn off **Full sharpness** in Settings. Text gets softer.

### Security

Both Macs prove they hold the same key before any picture or input is sent, but the stream is **not encrypted**. The host app sees key presses on its Mac so it can catch the brightness keys. It passes the rest through and records none.

### Known issues

- **No sound or clipboard sharing.** Windows on the other Mac's own screen don't appear in the stream.
- **Brightness sync is unreliable.** Brightness keys may not reach an external monitor, and reconnecting sets the other Mac to your level.
- **Open the other Mac's lid before quitting the host app.** With the lid closed, the streamed desktop may be its only screen, so quitting makes that Mac lock and sleep.
- **The large Mission Control name** hasn't been tested on a live desktop yet.
- **A macOS update could break it,** because it uses private macOS features to create the display and change brightness.

More detail, including how it works and the measurements, is in the [technical README](ThunderDisplay/README.md).

## Credit

ThunderDisplay exists because of **[Direct Screen Sharing](https://github.com/jaytel0/direct-screen-sharing) by [Jaytel](https://github.com/jaytel0)**, who had the idea of putting a second Mac one swipe away over Thunderbolt and built a polished app for it. If you want a signed download, guided pairing and automatic updates, use Jaytel's app.

This repository is a fork of it:

| Where | What | By |
| --- | --- | --- |
| [`ThunderDisplay/`](ThunderDisplay) | ThunderDisplay, a separate implementation that shares no code with the original | [mkandan](https://github.com/mkandan) |
| Everything else, except this page and its pictures | Direct Screen Sharing, with its app code unchanged | [Jaytel](https://github.com/jaytel0) |

Both are MIT licensed: [ThunderDisplay](ThunderDisplay/LICENSE) · [Direct Screen Sharing](LICENSE)

Original app: [README](docs/direct-screen-sharing.md) · [Guide](docs/guide.md)

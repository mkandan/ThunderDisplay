# ThunderDisplay

Shows one Mac's desktop full screen on another over a direct Thunderbolt cable, at up to 120 Hz, with mouse and keyboard control.

Inspired by [Direct Screen Sharing](https://github.com/jaytel0/direct-screen-sharing) by Jaytel. This is a separate implementation and shares no code with it.

## How it works
- The host creates a virtual display matching the viewer's screen, captures it with ScreenCaptureKit and encodes it as ProRes 422 LT. A scaled Retina desktop is streamed at its full drawn size (6400x2700 for "looks like 3200x1350"), so text is scaled once, as on the viewer's own desktop. On an M1 Pro, HEVC tops out near 70 fps at 5120x2160; the ProRes engine holds 120.
- The viewer decodes and draws with Metal, and shows its own pointer so the cursor has no stream delay.
- Measured M1 Pro to M5: 120 fps encoded with a test pattern, about 115 fps from a real 3840x1620-point desktop in motion while the host's GPU was also training a model. The stream uses about 2 Gb/s. These are 5120x2160 figures; at 6400x2700 the M1 Pro's encoder alone paces 120 fps under training load with little to spare (p50 13-16 ms, ceiling 118-127 fps, 3.1 Gb/s), so expect fewer frames from a busy desktop. Turn off **Full sharpness** in Settings to stream the panel's 5120x2160 instead: smoother, softer text.
- `bench/enc.swift` measures encoder speed and `bench/sharp.swift` scores each stage's sharpness against a lossless capture.

## Set up
Needs two Apple silicon Macs, macOS 15 or later, the Xcode command line tools and a Thunderbolt cable.

1. On one Mac, create a pairing key, then copy the file to the same path on the other:
   ```sh
   mkdir -p -m 700 ~/Library/Application\ Support/ThunderDisplay
   (umask 077; head -c 32 /dev/urandom > ~/Library/Application\ Support/ThunderDisplay/pairing.key)
   ```
2. On the Mac to be shown, run `./build.sh host`, open `build/ThunderDisplay Host.app`, and allow Screen Recording and Accessibility.
3. On the Mac with your display, run `./build.sh client` and open `build/ThunderDisplay.app`.

Swipe or use ⌃arrows to change Spaces. ⌃⌥⌘, opens Settings, ⌃⌥⌘F toggles full screen, ⌃⌥⌘Q quits.

## Closing the lid
While a viewer is connected, closing the host's lid doesn't put it to sleep, on battery or power. ThunderDisplay tells macOS's kernel not to sleep on lid close, which needs no admin rights. The viewer does the same while it streams to its own external monitor. After a disconnect the host stays awake for a minute, then follows the rule for a real monitor: awake on power, asleep on battery. If the app quits or crashes, a watcher process turns normal sleep back on after a minute. A closed Mac runs hotter, and macOS can still sleep it for heat or an empty battery.

## Brightness
The menu bar dropdown on either Mac has a slider for every physical screen on both: built-in panels and external monitors. Each one changes that screen's own backlight, so the host's panel can stay dark while the stream stays bright. A screen that can't be changed is greyed out with the reason.

The viewer also lists the streamed desktop, marked with a blue play icon and STREAM. Its slider darkens only the streamed picture, never a backlight, and stops at 15% so the desktop can't go black.

With "Keep Brightness in Sync" on, the screen showing the remote desktop and the host's built-in panel move together, and both show a link icon. Every other slider still moves only its own screen.

Both Macs need this version. Mixed versions still stream, but the newer app asks you to update the other one. `./test.sh` checks the sliders and their messages with fake screens.

## Security
Both Macs must hold the same key, and traffic only uses the Thunderbolt bridge. The stream is authenticated when it connects but **not encrypted**. The host app can see every key press on its Mac so it can catch the brightness keys; it passes the rest through and records none.

## Known issues
- Brightness sync is unreliable: brightness keys on the viewer may not reach an external monitor, and enabling sync or reconnecting sets the host to the viewer's level. External monitors need BetterDisplay running on the Mac they are plugged into. Its brightness keys carry on from its own level, not from where a slider was left.
- **Host with its lid closed:** the streamed desktop may be its only screen. The host app keeps it alive when the viewer disconnects, but quitting the host app removes it. macOS then locks, and sleeps after about a minute unless the app is reopened. Open the lid before quitting or updating.
- The large name in Mission Control hasn't been tested on a live desktop yet.
- No audio or clipboard sharing. Windows on the host's own screen don't appear in the stream.
- Uses private macOS APIs (`CGVirtualDisplay`, `DisplayServices`), so a macOS update could break it.

Stats are written every 2 s to `~/Library/Logs/ThunderDisplay.log`. `--client --windowed --test-pattern` tests the link without any permissions.

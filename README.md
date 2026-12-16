# ThunderDesk
Shows one Mac's desktop full screen on another over a direct Thunderbolt cable, up to 5120x2160 at 120 fps.

- Host (MacBook Pro): `./build.sh host`, needs Screen Recording and Accessibility.
- Viewer (MacBook Air): `./build.sh client`. Swipe or ⌃arrows to change Spaces, ⌃⌥⌘, opens Settings (markers, desktop size), ⌃⌥⌘Q quits, ⌃⌥⌘F toggles full screen.
- Both need the same 32-byte `~/Library/Application Support/ThunderDesk/pairing.key`. Traffic is authenticated but not encrypted, and only uses `bridge0`.
- Stats every 2 s in `~/Library/Logs/ThunderDesk.log`. `--client --windowed --test-pattern` tests without permissions.
- ProRes LT is used because M1 Pro HEVC tops out near 70 fps at this size.

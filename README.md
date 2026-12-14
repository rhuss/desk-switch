# desk-switch

Hammerspoon module for two Macs that share one Lenovo ThinkVision P40w-20 with its built-in KVM switch:

- one hotkey to switch the monitor (and keyboard and mouse) to the other Mac,
- one hotkey to turn picture-by-picture (PBP) on and off,
- one hotkey to swap the left and right PBP halves,
- Spotify playback that follows you to the Mac you switch to.

Each Mac runs its own copy. The Macs never talk to each other: they talk to the monitor over DDC and to the Spotify Web API. That keeps it usable when the two Macs sit on separated networks (for example a work laptop behind its own firewall).

## Hotkeys

| Keys | Action |
|---|---|
| ⌃⌥⌘M | Switch to the other Mac (full screen). Faster than the monitor's double-Shift eKVM hotkey. In PBP it only shows a hint: the keyboard moves between the halves with double Shift. |
| ⌃⌥⌘P | PBP on (inputs from `pbpLeft`/`pbpRight`, default Thunderbolt left, HDMI right), or PBP off landing full screen on this Mac. |
| ⌃⌥⌘T | Swap the left and right halves while PBP is on (the monitor menu's swap). |
| ⌃⌥⌘S | Move Spotify playback to this Mac. The first time, this starts the Spotify login. |

Automatic handoff: when keyboard and mouse arrive at a Mac in full-screen mode (hotkey or double Shift), and Spotify is playing on the other Mac, playback moves here about 3 seconds later. Paused music stays paused, music on a phone or speaker is never taken over, and nothing moves automatically while PBP is on.

## Requirements

- macOS, [Hammerspoon](https://www.hammerspoon.org) 1.1 or later
- [BetterDisplay](https://github.com/waydabber/BetterDisplay) with its CLI (`betterdisplaycli`) for DDC
- A P40w-20 with the KVM set up in its menu: `KVM` on, `USB-B-Quelle` (USB-B source) set to the input of the Mac on USB-B, `eKVM` optional
- Spotify Premium and a Spotify developer app (free) for the music handoff

## Setup

1. Clone into Hammerspoon's config directory:

   ```
   git clone https://github.com/rhuss/desk-switch ~/.hammerspoon/desk-switch
   ```

2. Create a Spotify developer app at the Spotify developer dashboard: Web API only, redirect URI made of `http`, `127.0.0.1`, your chosen port (default `39517`) and `/callback`. Copy the client ID. No client secret is needed: the login uses PKCE.

3. Copy `desk-config.example.lua` to `~/.hammerspoon/desk-config.lua` and fill it in: this Mac's name, its own and the other Mac's input code, the client ID and both Macs' Spotify device names. Keep this file out of git.

4. Load it from `~/.hammerspoon/init.lua`:

   ```lua
   package.path = os.getenv("HOME") .. "/.hammerspoon/desk-switch/?.lua;" .. package.path
   require("desk").start(dofile(os.getenv("HOME") .. "/.hammerspoon/desk-config.lua"))
   ```

5. Reload Hammerspoon and press ⌃⌥⌘S once to log in to Spotify. The refresh token goes to the login keychain (service `desk-spotify`).

To find the Spotify device names, play something on each Mac and look at the device list in the Spotify app, or ask the API (`GET /v1/me/player/devices`).

## DDC codes (P40w-20)

Found by reading all VCP codes before and after changing a setting in the monitor menu, and from the device tables shipped with Lenovo's Accessories and Display Manager.

| VCP | Meaning | Values |
|---|---|---|
| `0x60` | Input | `0x31` Thunderbolt, `0x11` HDMI, `0x0F` DisplayPort; PBP: `0x1131` (Thunderbolt left, HDMI right) |
| `0xA5` | PiP/PbP mode, value in the high byte | `0` off, `256` PiP, `512` PbP |
| `0xF0` | Audio source | input codes as above |

Notes:

- Changing the input by DDC moves the KVM (USB) with it.
- To turn PBP off and land on a given Mac, set that Mac's input first, then `0xA5 = 0`; otherwise the monitor falls back to HDMI.
- Starting PBP while HDMI is on screen makes the monitor report a PBP error and show HDMI on both halves. On the HDMI Mac, set `pbpStartFrom = 0x31` in the config: PBP then starts via the Thunderbolt input.
- No DDC code moves the keyboard between the PBP halves; use the monitor's double-Shift eKVM hotkey.
- `betterdisplaycli` sometimes prints `Failed.` for writes that took effect, so desk-switch always verifies by reading back and retries once.

## Tests

The decision logic is pure Lua and runs without Hammerspoon:

```
lua test_desk.lua
```

or inside Hammerspoon (needs `require("hs.ipc")` in `init.lua`):

```
hs -c 'return dofile(os.getenv("HOME").."/.hammerspoon/desk-switch/test_desk.lua")'
```

## Troubleshooting

- **The Spotify login page cannot reach the callback.** Another program holds the port. Terminal tools that turn local URLs into clickable links may bind loopback ports they see in your output (Corgi does). desk-switch checks this and tells you; pick another `redirectPort` and update the redirect URI in the Spotify app.
- **`hs -c` hangs.** An open Hammerspoon menu or dialog blocks its main thread; close it. Right after a reload the first `hs -c` call may also hang; retry.

## License

MIT

# KeyClack

Makes your Mac keyboard (and mouse) sound like real ones. A small menu bar app: pick a switch, set the volume, type.

## Features

- **14 keyboard sounds** — Alpaca, Blue Alps, Box Navy, Cherry MX Black / Blue / Brown, Gateron Black Ink / Red Ink, Hayyoth's Keyboard, Holy Panda, NK Cream, Topre, Turquoise Tealios, WOB Rainy 75 PRO
- **2 mouse sounds** — ASMR Mouse (separate sounds for left, right and other buttons) and Hayyoth's Mouse
- Space, Enter and Backspace get their own sounds where the switch has them
- Each key keeps its own sound, so hammering one key sounds like one key, with a tiny pitch wobble so it isn't robotic
- Separate volume slider and mute button for keyboard and mouse; muting slides the slider to 0 and unmuting brings back your level
- Launch at login
- Follows your audio output when you switch to headphones or speakers
- Menu bar only — no Dock icon, no windows

## Requirements

- macOS 13 or later
- Xcode Command Line Tools: `xcode-select --install`

## Build and install

```sh
./build.sh --install
```

This builds the app, quits any running copy, replaces `/Applications/KeyClack.app` and opens it. Plain `./build.sh` only builds `KeyClack.app` next to the script.

### Accessibility permission

KeyClack needs Accessibility access to hear key presses in other apps. On first launch macOS asks for it: turn on **KeyClack** in System Settings → Privacy & Security → Accessibility. The menu bar icon shows a warning triangle until it's granted.

`build.sh` signs the app with your Apple Development certificate if you have one, so the permission survives rebuilds. Without a certificate it falls back to an ad-hoc signature, and macOS forgets the permission after every rebuild. If the permission gets stuck (switched on, but no sound), reset it and grant it again:

```sh
tccutil reset Accessibility com.local.keyclack
```

## Using it

Click the keyboard icon in the menu bar:

- **Keyboard** — speaker (mute), volume slider, and the switch picker (plays a preview click)
- **Mouse** — speaker (mute), volume slider, and the current mouse sound (hover to pick another)
- **Launch at Login** — start KeyClack when you log in

Mute keeps your volume level and just shows the slider at 0. Dragging the slider to 0 also counts as muted; the speaker does nothing then, so drag the slider back up.

From the terminal:

```sh
open -a KeyClack                     # start
osascript -e 'quit app "KeyClack"'   # quit
```

## Notes

- **The audio engine sleeps after a minute without sound**, so an idle KeyClack uses no CPU and doesn't keep your Mac awake. Any key, click, mouse movement or scroll wakes it; the first click after a break can be a touch late.
- **Bluetooth headphones add ~150–250 ms of delay.** That's Bluetooth itself, not the app; wired headphones and the Mac's speakers have no noticeable delay.
- **Only key presses make a sound, not releases.** The separate release recordings clashed with the press sounds and caused static. The `*-up.mp3` files are still bundled, just not played.
- **Cherry MX Blue has no release file** on purpose: it was mostly hiss. WOB Rainy 75 PRO never had one.
- **The mouse clicks on press only.** Its sounds, and Hayyoth's Keyboard, are WAV, cut to start right at the click, since re-encoding to mp3 adds silence (a delay) at the start. Left and right also have release recordings (`*-up.wav`), kept but not played: they collided with the press on fast clicks.

## Project layout

```
main.swift   the whole app (audio engine, menu, key listening)
build.sh     compiles, bundles sounds/, signs
Info.plist   app bundle metadata
sounds/      one folder per switch: key-down*.mp3 (variants, spread across keys), key-up.mp3,
             space/enter/backspace-down/up.mp3
             (mp3 or wav), plus sounds/mouse/<pack>/: left/right-down/up.wav, other-down.wav
```

Adding a switch: drop a folder into `sounds/` using those file names, add it to `Switch.all` in `main.swift`, and rebuild. A mouse pack works the same way, in `sounds/mouse/` and `MousePack.all`; buttons without a sound use the left click.

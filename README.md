# KeyClack

Makes your Mac keyboard (and mouse) sound like real ones. A small menu bar app: pick a switch, set the volume, type.

## Features

- **13 keyboard sounds** — Alpaca, Blue Alps, Box Navy, Cherry MX Black / Blue / Brown, Gateron Black Ink / Red Ink, Holy Panda, NK Cream, Topre, Turquoise Tealios, WOB Rainy 75 PRO
- **Mouse clicks** — separate sounds for left, right and other buttons
- Separate sounds for press and release, plus Space, Enter and Backspace where the switch has them
- Slight random pitch and volume on every click, so repeated keys don't sound robotic
- Separate volume slider and mute button for keyboard and mouse; **⌃⌥⌘M** mutes both from any app
- Launch at login
- Follows your audio output when you switch to headphones or speakers
- Menu bar only — no Dock icon, no windows

## Requirements

- macOS 13 or later
- Xcode Command Line Tools: `xcode-select --install`

## Build and install

```sh
./build.sh
mv KeyClack.app /Applications/ && open /Applications/KeyClack.app
```

Replacing an existing install:

```sh
osascript -e 'quit app "KeyClack"'
rm -rf /Applications/KeyClack.app
mv KeyClack.app /Applications/ && open /Applications/KeyClack.app
```

### Accessibility permission

KeyClack needs Accessibility access to hear key presses in other apps. On first launch macOS asks for it: turn on **KeyClack** in System Settings → Privacy & Security → Accessibility. The menu bar icon shows a warning triangle until it's granted.

`build.sh` signs the app with your Apple Development certificate if you have one, so the permission survives rebuilds. Without a certificate it falls back to an ad-hoc signature, and macOS forgets the permission after every rebuild. If the permission gets stuck (switched on, but no sound), reset it and grant it again:

```sh
tccutil reset Accessibility com.local.keyclack
```

## Using it

Click the keyboard icon in the menu bar:

- **Keyboard** — speaker (mute), volume slider, and the switch picker (plays a preview click)
- **Mouse** — speaker (mute) and volume slider
- **Launch at Login** — start KeyClack when you log in

From the terminal:

```sh
open -a KeyClack                     # start
osascript -e 'quit app "KeyClack"'   # quit
```

## Notes

- **Bluetooth headphones add ~150–250 ms of delay.** That's Bluetooth itself, not the app; wired headphones and the Mac's speakers have no noticeable delay.
- **Cherry MX Blue has no release sound** on purpose: its release recording was mostly hiss and caused static.
- **WOB Rainy 75 PRO and the mouse have press sounds only** — their recordings don't include a release.

## Project layout

```
main.swift   the whole app (audio engine, menu, key listening)
build.sh     compiles, bundles sounds/, signs
Info.plist   app bundle metadata
sounds/      one folder per switch: key-down*.mp3, key-up.mp3, space/enter/backspace-down/up.mp3
             plus sounds/mouse/: left.mp3, right.mp3, other.mp3
```

Adding a switch: drop a folder into `sounds/` using those file names, add it to `Switch.all` in `main.swift`, and rebuild.

## Credits

Switch sounds come from [Typer's Guild](https://typersguild.com/mechanical-key-sounds). WOB Rainy 75 PRO is by Laika/Raika (personal use only); the mouse sounds are by Angel Lozano. All sounds belong to their owners; check their terms before redistributing builds that include them.

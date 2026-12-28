# WinSearch

⌥Space opens a Spotlight-style search over every open macOS window — type to
filter by app or title, ⏎ jumps straight to it (unminimizes, raises, focuses).

Native AppKit app, no dependencies, no Xcode project: one `swiftc` invocation
produces a signed `.app` bundle.

## Features

- Global hotkey (⌥Space) → Liquid Glass search overlay (`NSGlassEffectView`) on the screen the pointer is on
- Every open window: app icon, title, app name, and a `Minimized` / `Hidden` /
  `Other Desktop` badge
- Ordered like ⌘⇥: frontmost app first, each app's windows front-to-back
- Ranked search: word-start and title-prefix matches first, matched text in bold
- Jumping unhides the app, unminimizes and raises the window, and focuses it
- Chromium/Electron apps included (AXManualAccessibility nudge)
- Cached list paints instantly; refreshes run in the background, and a hung app
  can't stall them (0.5 s AX timeout)
- In-overlay guidance when Accessibility access is missing; picks up the grant
  without a relaunch
- Launch at Login, from the menu bar icon

## Requirements

- macOS 27+ (uses `NSGlassEffectView`; built against the 27.x SDK)
- Apple Command Line Tools (`xcode-select --install`) — no full Xcode needed
- `openssl` (ships with macOS)

## First-time setup (once per machine)

```sh
./setup-identity.sh   # self-signed "WinSearch Local" signing identity
./build.sh            # compile, assemble WinSearch.app, sign
./install.sh          # install to /Applications, relaunch
```

Without the identity the app still builds and runs (ad-hoc signature), but
macOS then asks for Accessibility again after every rebuild.

## Permissions (granted once, in System Settings)

| Permission | Needed for | Without it |
| --- | --- | --- |
| **Accessibility** | reading window titles, focusing/unminimizing windows | the app cannot list or activate anything; the system prompt appears on first launch |
| **Screen Recording** (optional) | titles of windows on **other desktops/Spaces** (read from the window server) | other-Space windows are hidden from the list |

After granting Screen Recording the app restarts itself once to pick it up.
Revoking and re-granting later is detected the same way.

## Signing

macOS attaches Accessibility grants to the app's **code signature**. Ad-hoc
signatures change on every build, which would mean re-granting every build.
`build.sh` therefore signs with a self-signed identity whose designated
requirement is `identifier com.bensonshen.winsearch` + your certificate —
stable across rebuilds.

The common name must stay
`WinSearch Local` (that is what `build.sh` looks for), or edit the identity
detection in `build.sh`. The private key lives in the login keychain only
(ACL-limited to `/usr/bin/codesign`); the on-disk copy is removed after import.

## Usage

| Key | Action |
| --- | --- |
| type | AND-match words against app name + window title (best match is selected) |
| `↓` `↑` / `⇥` `⇧⇥` / `⌃N` `⌃P` | move selection |
| `⇞` `⇟` · `⌘↑` `⌘↓` | page · first / last |
| `⏎` | jump to the selected window (top window when nothing is selected) |
| `esc` | clear the query; press again to close and return to the previous app |
| `⌘W` | close |
| pointer | hovering selects, a click jumps |

The menu bar icon opens **Search Windows**, permission shortcuts when
something is missing (**Allow Accessibility Access…**, **Show Windows on Other
Desktops…**), **Launch at Login**, **About**, and **Quit**. Opening
WinSearch.app again while it runs also brings up the overlay.

## Changing the hotkey

Two constants at the top of `Sources/HotKey.swift` (`hotKeyCode`,
`hotKeyModifiers`), then rebuild.

## Known limitations

- Activating a specific window that lives on another Space raises the app's
  key window — macOS has no public API to target a hidden window directly.
  Press ⌥Space again after the switch and pick from the now-visible list.
- Some apps expose their accessibility tree lazily; the app nudges
  Chromium-family processes (`AXManualAccessibility`) but a few apps may need
  one interaction first.
- Fullscreen-Space windows are listed but jump to the app's key window, same
  as above.

## Uninstall

```sh
killall WinSearch 2>/dev/null
rm -rf /Applications/WinSearch.app
tccutil reset Accessibility com.bensonshen.winsearch
tccutil reset ScreenCapture com.bensonshen.winsearch
security delete-identity -c "WinSearch Local"
security remove-trusted-cert certs/cert.pem   # if the repo copy exists
```

The last two commands also drop the signing identity and its code-signing
trust setting from the login keychain.

## Project layout

| Path | Contents |
| --- | --- |
| `Sources/main.swift` | app entry, menu bar item and menus, launch at login |
| `Sources/WindowIndex.swift` | window enumeration (AX + CGWindowList merge by window ID), ordering, search, activation |
| `Sources/Permissions.swift` | Accessibility / Screen Recording checks and Settings links |
| `Sources/Overlay.swift` | overlay panel, search field, results list, refresh scheduling |
| `Sources/ResultViews.swift` | results table, row highlight, row cell |
| `Sources/HotKey.swift` | Carbon `RegisterEventHotKey` global hotkey |
| `Tools/make_icon.swift` | regenerates `Resources/AppIcon.icns` |
| `build.sh` / `install.sh` | build + sign / install + restart |
| `setup-identity.sh` | create the `WinSearch Local` signing identity |

---

Built with ❤️ by [YuMo](https://yumolab.com).

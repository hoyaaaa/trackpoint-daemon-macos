# TrackPointD for macOS

<p align="center">
  <img src="TrackPointD.png" width="160" alt="TrackPointD — dark rounded rectangle with a centered red TrackPoint dot">
</p>

A native menu bar companion for the Lenovo ThinkPad TrackPoint Keyboard II. It
implements the useful parts of Lenovo's Windows control-panel software without
drivers or third-party dependencies.

## Versions and updates

The menu's **Check for Updates…** compares the running version with GitHub's
latest published stable Release and shows its patch notes inside the app.
For Homebrew installations, **Upgrade and Reopen** refreshes only the official TrackPointD tap,
runs the existing local brew and shows progress, verifies the installed version/signature and reopens the app.
TrackPointD enhancements pause during installation; preferences are preserved.
An error shows details and restores the previous enabled/paused state. If a
release has not reached the brew formula yet, installation waits for a later try.
Source installations can use **Release Page** instead. Checks remain manual;
release notes render headings, lists, emphasis and code locally. Remote images,
HTML and active links are not loaded or executed.
See [CHANGELOG.md](CHANGELOG.md) for patch notes and [RELEASING.md](RELEASING.md)
for versioning, release publication and package promotion.

Homebrew support uses this repository as a custom tap:

```bash
brew tap hoyaaaa/trackpointd https://github.com/hoyaaaa/trackpoint-daemon-macos
```

Install or upgrade the latest stable package:

```bash
brew install hoyaaaa/trackpointd/trackpointd
brew update && brew upgrade hoyaaaa/trackpointd/trackpointd
trackpointd
```

`--HEAD` explicitly selects development builds instead of the stable Release.
Quit TrackPointD before upgrading; use `trackpointd` to reopen afterward.
Homebrew builds locally and does not register Login Items or grant permissions.
Use one installation method at a time. Ad-hoc signatures can require privacy
permission approval again after an upgrade.

### Keep a local signing identity across rebuilds

Homebrew source builds and `install.sh` automatically create a dedicated
`TrackPointD Local Code Signing` certificate in the login keychain on first use,
then reuse that certificate and private key on subsequent builds. Homebrew builds
in isolation; the `trackpointd` launcher and in-app updater sign the installed
bundle afterward, outside Homebrew's build and post-install sandbox. Run
`trackpointd` once after a manual brew install/upgrade before opening the app
bundle directly or adding it to Login Items. No paid Apple
Developer subscription or additional dependency is needed. macOS may ask you to
unlock the login keychain or approve `/usr/bin/codesign` using the key. This is
local signing, not Developer ID distribution or notarization.

Existing certificates are never deleted or regenerated automatically. A locked
keychain, missing private key or signing failure stops installation instead of
silently switching to ad-hoc signing. Concurrent setup fails safely; retry after
the other installation finishes. Temporary private-key files are owner-only and
removed when setup exits. The permanent key remains in the login keychain.

For an existing custom certificate, optionally pin its 40-character SHA-1
fingerprint in `~/.config/trackpointd/signing-identity` (public fingerprint only).
`TRACKPOINTD_SIGN_IDENTITY` overrides this file and automatic setup. Tests use
`TRACKPOINTD_SIGN_IDENTITY=-` to avoid keychain access. No privacy grants are
reset automatically, and no system-wide certificate trust is added.

The first switch from ad-hoc signing needs one permission registration. Verify
Accessibility and Input Monitoring survive a second, differently built app on the
same Mac before relying on continuity. Replacing the certificate/private key or
changing the app identifier can require approval again. Keep the key in Keychain;
do not commit or export it into the repository.

## Version 2 highlights

- Rebuilds the settings window around Lenovo's Windows layout: an
  `External TrackPoint Keyboard` page plus the original F12 `Modify…` flow.
- Separates macOS permissions and platform-specific extras into a dedicated
  function-based tabs so keyboard, pointer and permission controls are easy to find.
- Sends the keyboard's real hardware speed setting instead of pretending with
  a made-up acceleration curve.
- Supports both official transports: USB receiver `17EF:60EE` and Bluetooth LE
  `17EF:60E1`.
- Adds the Windows `ThinkPad Preferred Scrolling` switch and parses the native
  horizontal/vertical wheel reports.
- Adds the Windows F12 star-key actions: open up to four files/apps, open a web
  site, or type saved text.
- Adds Fn Lock control and reapplies keyboard settings after reconnect or wake.
- Maps the confirmed F4 and F8 vendor reports to default-input microphone mute
  and macOS Notification Center.
- Moves both modifier remaps to exact-device `hidutil` rules. Other keyboards
  and the user's global remaps are no longer touched.
- Removes all global mouse acceleration/defaults changes.
- Fixes the recursive middle-click event loop, event-tap state recovery, and
  exact-device input delivery.
- Replaces the in-place installer with build, self-test, sign, verify, then a
  staged replacement with rollback.

## Settings UI

Click the white keyboard icon in the menu bar, then **Settings…**. Its center
dot is red when connected, orange when attention is required, and dark gray
when the keyboard is disconnected.

A status line says whether the sensitivity level was applied to the keyboard
or saved for its next connection. **TrackPointD Enabled** in the
menu pauses remaps, shortcuts, and scrolling enhancements while leaving basic
pointer input available. Scroll speed is controlled by the device/OS wheel policy, without an app-specific
multiplier. See [Windows scrolling policy](docs/windows-scrolling.md).

Settings are grouped by function:

- **TrackPoint:** pointer sensitivity, Preferred Scrolling, middle-click blocking,
  and sensitivity comparison buttons.
- **Keyboard:** Fn Lock, modifier remaps and the F12 user-defined action.
- **Permissions:** device status, Accessibility and Input Monitoring.
- **Supported Models:** model/transport support and experimental-device guidance.

The Windows-style light theme retains the original keyboard/F12 imagery, blue
title bar and rectangular controls. The F12 editor preserves the Windows mode
picker, file list, URL/text fields and OK/Cancel flow. Image provenance is in
`Resources/README.md`. Group headings, content padding and control rows use a
shared coordinate space without native macOS group-box insets.

The main dialog's OK/Cancel/Apply controls commit or discard sensitivity,
Preferred Scrolling and F12 edits. Other pointer/keyboard options apply
immediately. In **Permissions**, **Request Access…** invokes Apple's native
permission API and opens the corresponding System Settings pane and draggable
app helper. Only the user can approve the final switch; the button becomes
**Open Settings…** after the request has been handled.

| Setting | What it does | Origin |
|---|---|---|
| Pointer Sensitivity | Hardware level 1–9, default 5 | Lenovo Windows parity |
| ThinkPad Preferred Scrolling | Middle button + stick, vertical and horizontal | Lenovo Windows parity |
| User Defined Key (F12 ★) | Files/apps, HTTP(S) URL, text, or disabled | Lenovo Windows parity |
| Fn Lock | Standard F1–F12 vs. icon actions | Keyboard firmware |
| Right Option shortcut (Extras tab) | Right Option by default; optionally sends a recorded key or combination instead (e.g. ⌃Space to switch input sources, or F18 via **Use F18**), with per-app overrides | macOS adaptation |
| Left Opt ↔ Left Cmd | Mac-style physical modifier order | macOS adaptation |
| Scroll Speed | Vertical and horizontal TrackPoint scrolling on USB and Bluetooth | macOS adaptation |
| Block Middle Click | Swallows the middle-button click while the keyboard is connected, so middle-button scrolling no longer opens links in new tabs (off by default) | macOS adaptation |

Saved text is stored in macOS user defaults as plain text. Do not put passwords
or sensitive personal information in the F12 text action.

## What Lenovo's Windows program actually provides

Lenovo's public package is version `1.0.8.06241` (2021-08-17). Its Control
Panel page, **External TrackPoint Keyboard**, exposes exactly three user-facing
settings:

1. Pointer speed: nine positions, internal value 0–8, default 4. The device
   receives 1–9, default 5.
2. ThinkPad Preferred Scrolling: on by default.
3. F12 user-defined action: open files/apps, open a web site, or enter text.

The package has no published source. Inspection of Lenovo's official installer
(`SHA-256 d14fc7c06306db52fb9c0b01b50efdba0b89dfdae6f75d9ff22bf5198189b3c5`)
shows a user-space stack rather than a custom kernel driver:

| Windows component | Role established from the package |
|---|---|
| `ADDPage.dll` | External TrackPoint Keyboard Control Panel UI |
| `SetSpeed.exe` + `fsHid*.dll` | HID configuration reports |
| `HScrollFun.exe` | Raw Input vertical/horizontal scrolling |
| `HKF12.exe` | F12 files/apps, URL, and text actions |
| `osd.exe` + `ExternalTPKBSvc.exe` | Hotkeys, OSD, and settings reapply |

| Windows behavior | macOS status |
|---|---|
| Hardware pointer speed 1–9 | Implemented over USB and BLE |
| Preferred vertical/horizontal scrolling | Native firmware reports with observed Windows wheel batching |
| Middle click when no scroll occurred | Implemented with deferred click, matching the Linux state machine |
| F12 files/apps, URL, text | Implemented; up to four files/apps |
| Fn+Esc / Fn Lock | Implemented and persisted |
| F9 Settings, F10 Bluetooth, F11 keyboard settings | Adapted to the equivalent macOS panes/UI |
| Fn+PrtSc snipping tool | Adapted to macOS interactive screenshot |
| Volume and brightness keys/OSD | Handled by macOS when the host exposes the standard usages |
| F4 microphone mute | Toggles the current default input through CoreAudio when that device exposes a writable mute control |
| F8 Action Center | Adapted to macOS Notification Center using the documented Fn-N shortcut |
| F7 external-display management; SysRq/Break/Scroll Lock/Pause | Not emulated; no stable exact macOS equivalent |
| Fn+4 sleep | Standard HID System Sleep report is left to macOS; no duplicate event is synthesized |
| Swift Pair | Windows-only; use normal macOS Bluetooth pairing |
| Pairing mode, LEDs, six-key assistive input | Keyboard firmware; no daemon implementation needed |

So the Windows control panel's three configurable features are all present,
but the complete Windows experience is not a 100% clone. Windows-only OS
integrations and Lenovo OSD behavior remain intentionally outside the parity
claim.

Right Option keeps working as Right Option until you change it in the Extras
tab. You can record any key or combination as its default (for example the
shortcut you use to switch input sources) and add apps that should receive a
different key. For example, if Right Option switches input sources on the Mac,
add Windows App → Right ⌥ so a remote Korean Windows session still receives
Right Alt, which can be mapped to its Hangul key there.

Natural scrolling, modifier swaps and the Right Option shortcut are useful
macOS additions, not Lenovo Windows features. Press-to-Select is deliberately
not included: Keyboard II exposes no pressure/Z signal or native command, so
ordinary pointer movement cannot be distinguished reliably from a press.

## Requirements

- macOS 12 or newer
- ThinkPad TrackPoint Keyboard II:
  - USB receiver: VID `0x17EF`, PID `0x60EE`
  - Bluetooth LE: VID `0x17EF`, PID `0x60E1`
- ThinkPad Compact Bluetooth Keyboard with TrackPoint (VID `0x17EF`, PID `0x6048`): detected for the
  menu status and software pointer sensitivity. Scrolling requires physical-hardware verification. Hardware settings (pointer speed, Fn Lock), F12 and the
  modifier remaps are not implemented for this model.
- Xcode Command Line Tools (`xcode-select --install`)
- Accessibility and Input Monitoring permission for TrackPointD

Other Lenovo devices do not activate the daemon. The settings window's
**Supported Models** tab lists these models and their limitations.

### Compact support: experimental, hardware verification needed

**Compact support has not been verified on physical hardware.** Passing the build
and protocol self-tests does not establish that this keyboard works correctly.
If you own this model, please [report your test results](https://github.com/hoyaaaa/trackpoint-daemon-macos/issues),
including macOS version, model/VID:PID, and which checks passed or failed:

- Detection, disconnect/reconnect, and sleep/wake recovery.
- Pointer sensitivity at levels 1 and 9.
- Middle click without movement and middle-button scrolling on both axes.
- Scroll-speed adjustment on both axes; check for duplicate scrolls or unwanted clicks.
- Ordinary typing and modifiers remain unchanged.
- If available, repeat with a Keyboard II also connected.

With multiple keyboards connected, hardware sensitivity success is tracked per
device, so a Keyboard II does not disable Compact's software fallback. Input
origin is inferred from recent device movement; when hardware-adjusted and
software-adjusted devices move within the same 50 ms window, software scaling
is skipped to avoid applying sensitivity twice. Simultaneous use is also
unverified on physical hardware.

## Install or upgrade

```bash
git clone https://github.com/hoyaaaa/trackpoint-daemon-macos.git
cd trackpoint-daemon-macos
bash install.sh --check   # build and verify without installing
bash install.sh
```

The installer uses the same automatic local signing setup as Homebrew. Set
`TRACKPOINTD_SIGN_IDENTITY` to a specific signing identity to override it, or `-`
for an explicitly ad-hoc build. `--check` builds and verifies without installing;
it can still create a signing identity unless you explicitly choose `-`.

This script is for building on the Mac that will run the app. A prebuilt app
for public GitHub Releases must additionally use a Developer ID Application
certificate, hardened runtime, Apple notarization, and stapling in the release
pipeline; a local Apple Development signature is not a public distribution
signature.

The installer builds a separate app, runs its protocol self-test, signs and
verifies it, and only then replaces the installed copy. A failed upgrade rolls
back to the previous app.

Grant both permissions. In **Settings → Permissions**, click the button
beside each permission. A small helper window stays below the macOS settings
window: drag its TrackPointD icon into the permission list, then turn it on.
The icon points to the running `.app`, including Homebrew's current version.
Use **Show in Finder** or the settings pane's **+** button if dragging is unavailable.
The helper closes after approval or when either settings window is closed.
If TrackPointD is enabled in macOS but still not allowed in the app, remove its
old entry with **−**, then drag the current app into the list again. This can be
necessary after an ad-hoc upgrade; switching the old entry on does not replace
its signing identity. Follow any macOS request to reopen the app.
Only you can approve access. The helper does not change TCC or prevent macOS from
requiring approval again after an ad-hoc-signed upgrade.

The two permission panes are:

1. **System Settings → Privacy & Security → Accessibility → TrackPointD**
2. **System Settings → Privacy & Security → Input Monitoring → TrackPointD**

If an existing permission stops working after a new build, toggle TrackPointD
off and on in that pane. The installer does not erase TCC permissions.

Karabiner-Elements cannot modify this keyboard at the same time as TrackPointD:
its **Modify events** mode takes exclusive ownership, so TrackPointD cannot
confirm TrackPoint movement. In Karabiner-Elements → **Devices**, turn off
**Modify events** for **TrackPoint Keyboard II**. TrackPointD supplies its own
device-only modifier remaps; other keyboards can remain enabled in Karabiner.
If the dot remains orange after moving the stick, quit and reopen TrackPointD
once.

## Uninstall

```bash
bash uninstall.sh
```

Uninstall removes the app, Login Item, legacy LaunchAgent, and the per-device
key-mapping property for the two TrackPoint Keyboard II IDs. If you manually
added other `hidutil` mappings to those exact IDs, reapply them afterward. No
other keyboard, global mouse setting, or privacy permission is changed.

## How it works

| Feature | Mechanism |
|---|---|
| Device detection | `IOHIDManager`, exact VID/PID matching |
| Hardware settings | `IOHIDDeviceSetReport` on attach, change, reconnect, and wake |
| Preferred scrolling | Report `0x16` on both transports; BLE standard vertical + vendor horizontal; fallback if needed |
| Middle click | Hold pending; emit click only if no wheel report/movement occurred |
| F12 and Lenovo hotkeys | Exact-device input-report callback |
| Key remaps | `hidutil --matching` for this model only |
| Pointer-origin confirmation | Manager-owned exact-device X/Y callback; no secondary HID queue |
| Software sensitivity fallback | One `kCGHIDEventTap`, fail-closed origin filter |

Configuration reports, independently reconstructed from public protocol facts:

| Transport | Report | Bytes |
|---|---|---|
| USB `60EE` | Feature report `0x13`, 8 bytes | `13 command value 00 00 00 00 00` |
| BLE `60E1` | Output report `0x18`, 3 bytes | `18 command value` |

Commands: `0x02` hardware speed, `0x05` Fn Lock, `0x09` Preferred Scrolling.
The USB receiver exposes separate keyboard, pointer and vendor-only interfaces.
Configuration is sent only to an interface advertising the required report;
see [the USB interface investigation](docs/usb-interfaces.md). The vendor-only
Feature `0x04` has no confirmed user-facing function and is left untouched.
The undocumented Windows initialization command is deliberately not sent.

The native wheel input report ID is `0x16` (22 decimal) on both USB and BLE.
BLE additionally sends standard vertical-wheel input, which passes through
unchanged. TrackPointD synthesizes only the vendor horizontal value, avoiding
double vertical scrolling. USB vertical input uses the observed Windows 80ms
batch policy; neither path uses a custom speed multiplier or pointer-motion
acceleration. See [the evidence and platform boundaries](docs/windows-scrolling.md).
Hotkey report `0x05` is 2 bytes over USB and 3 bytes over BLE; the BLE-only
middle-button report `0x15` is 9 bytes. All lengths and embedded IDs are checked
before a report is used.

## Contributing

**Feature additions and behavior changes (including bug fixes) must include
automated test code, and all tests must pass before merge.** Passing the existing
suite without tests for the changed behavior is not sufficient. See
[CONTRIBUTING.md](CONTRIBUTING.md) for test, hardware-verification and PR requirements.

## Automated tests and merge requirements

Run all non-interactive tests with `bash scripts/test.sh`. GitHub Actions runs
this command on macOS for pull requests into main and pushes to main.

Coverage includes protocol parsing, device filtering and lifecycle, hardware-setting
requests/failure fallback, key-remap combinations, USB/BLE scrolling and duplicate
suppression, pointer scaling, middle-click behavior, event-tap recovery, F12 actions,
hotkeys, microphone-mute failure paths, isolated preference persistence/startup
validation, settings/editor behavior, and installer upgrade/rollback/uninstall.
See [the test coverage matrix](tests/README.md) for boundaries and test files.

Runtime tests intercept device APIs, processes, URLs, audio changes and generated
input. Preferences use a fresh test-only suite. Installer tests use redirected
copies and intercepted commands in a temporary filesystem; the real installer
also runs in `--check` mode with ad-hoc signing, without installing anything.

Physical HID delivery and firmware behavior, actual OS permission approval,
Login Item registration, real app/URL launching and input delivery, and visual/
accessibility usability still require manual integration or hardware testing.

The `macOS tests` check must pass and the branch must be up to date before
anyone can merge into main; this test rule has no bypass. All files are owned by
`@hoyaaaa`, and other contributors need one code-owner approval. The separate
review rule allows only `@hoyaaaa` to bypass the review requirement when merging
a PR, including their own PRs. This does not bypass tests or permit direct pushes,
force pushes or main deletion. New commits dismiss prior review approvals.

## Build check

```bash
clang -O2 -fobjc-arc -mmacosx-version-min=12.0 \
  -o /tmp/trackpointd trackpointd.m \
  -framework Cocoa -framework ApplicationServices -framework CoreAudio \
  -framework IOKit -lm
/tmp/trackpointd --self-test
```

The middle-click regression test intercepts generated events instead of sending
mouse input to macOS. It checks scrolling and click suppression with the option
on/off, native deferred clicks, absence of motion-based scroll conversion, other mouse buttons, pause, and
keyboard disconnection:

```bash
clang -O2 -fobjc-arc -mmacosx-version-min=12.0 \
  -o /tmp/trackpointd-middle-test tests/block_middle_test.m \
  -framework Cocoa -framework ApplicationServices -framework CoreAudio \
  -framework IOKit -lm
/tmp/trackpointd-middle-test
```

## Research sources and licensing

- [Lenovo Windows download page](https://support.lenovo.com/us/en/downloads/ds543713-thinkpad-trackpoint-keyboard-ii-software-for-windows-7-windows-10)
- [Official English user guide](https://download.lenovo.com/consumer/options/trackpoint_keyboard_II_user_guide_en.pdf)
- [Official Korean user guide](https://download.lenovo.com/consumer/options/trackpoint_keyboard_II_user_guide_ko.pdf)
- [Linux `hid-lenovo.c`](https://github.com/torvalds/linux/blob/master/drivers/hid/hid-lenovo.c)
- [Linux Keyboard II support commit](https://github.com/torvalds/linux/commit/24401f291dcc4f2c18b9e2f65763cbaadc7a1528)
- [USB capture and descriptor from the Linux support report](https://gitlab.freedesktop.org/libinput/libinput/-/issues/547#note_1104344)
- [Linux resume/reapply fix](https://github.com/torvalds/linux/commit/2f2bd7cbd1d1)
- [tp2ctl protocol captures](https://github.com/telecastr/tp2ctl)
- [Karabiner-Elements input-grabbing architecture](https://github.com/pqrs-org/Karabiner-Elements/blob/main/DEVELOPMENT.md)

The Lenovo binaries are proprietary and are not copied or redistributed. Linux
is GPL-2.0-or-later; this MIT project uses protocol facts and an independent
implementation, not copied Linux source. Repositories without a clear license
were treated as behavioral references only.

## License

MIT © [hoyaaaa](https://github.com/hoyaaaa)

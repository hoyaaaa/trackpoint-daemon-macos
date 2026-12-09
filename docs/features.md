# Features and settings

## Settings window

Click the white keyboard icon in the menu bar, then **Settings…**. Its center
dot is red when connected, orange when attention is required, and dark gray
when the keyboard is disconnected.

A status line says whether the sensitivity level was applied to the keyboard
or saved for its next connection. **TrackPointD Enabled** in the menu pauses
remaps, shortcuts, and scrolling enhancements while leaving basic pointer input
available. Scroll speed is controlled by the device/OS wheel policy, without an
app-specific multiplier. See [Windows scrolling policy](windows-scrolling.md).

Settings are grouped by function:

- **TrackPoint:** pointer sensitivity, Preferred Scrolling, middle-click blocking,
  and sensitivity comparison buttons.
- **Keyboard:** Fn Lock, modifier remaps and the F12 user-defined action.
- **Permissions:** device status, Accessibility and Input Monitoring.
- **Extras:** the Right Option shortcut and per-app overrides.
- **Supported Models:** model/transport support and experimental-device guidance.

The Windows-style light theme retains the original keyboard/F12 imagery, blue
title bar and rectangular controls. The F12 editor preserves the Windows mode
picker, file list, URL/text fields and OK/Cancel flow. Image provenance is in
[Resources/README.md](../Resources/README.md). Group headings, content padding
and control rows use a shared coordinate space without native macOS group-box
insets.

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

## Right Option shortcut

Right Option keeps working as Right Option until you change it in the Extras
tab. You can record any key or combination as its default (for example the
shortcut you use to switch input sources) and add apps that should receive a
different key. For example, if Right Option switches input sources on the Mac,
add Windows App → Right ⌥ so a remote Korean Windows session still receives
Right Alt, which can be mapped to its Hangul key there.

While recording, **Use F18** selects F18. For switching input sources it works
better than ⌃Space: F18 is not dropped when pressed together with other keys,
and it switches faster.

## Compared with Lenovo's Windows program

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

Natural scrolling, modifier swaps and the Right Option shortcut are useful
macOS additions, not Lenovo Windows features. Press-to-Select is deliberately
not included: Keyboard II exposes no pressure/Z signal or native command, so
ordinary pointer movement cannot be distinguished reliably from a press.

## Version 2 highlights

- Rebuilds the settings window around Lenovo's Windows layout: an
  `External TrackPoint Keyboard` page plus the original F12 `Modify…` flow.
- Separates macOS permissions and platform-specific extras into dedicated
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

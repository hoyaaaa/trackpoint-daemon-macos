# How it works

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
see [the USB interface investigation](usb-interfaces.md). The vendor-only
Feature `0x04` has no confirmed user-facing function and is left untouched.
The undocumented Windows initialization command is deliberately not sent.

The native wheel input report ID is `0x16` (22 decimal) on both USB and BLE.
BLE additionally sends standard vertical-wheel input, which passes through
unchanged. TrackPointD synthesizes only the vendor horizontal value, avoiding
double vertical scrolling. USB vertical input uses the observed Windows 80ms
batch policy; neither path uses a custom speed multiplier or pointer-motion
acceleration. See [the evidence and platform boundaries](windows-scrolling.md).
Hotkey report `0x05` is 2 bytes over USB and 3 bytes over BLE; the BLE-only
middle-button report `0x15` is 9 bytes. All lengths and embedded IDs are checked
before a report is used.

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

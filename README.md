# TrackPointD for macOS

<p align="center">
  <img src="TrackPointD.png" width="160" alt="TrackPointD — dark rounded rectangle with a centered red TrackPoint dot">
</p>

A native menu bar companion for the Lenovo ThinkPad TrackPoint Keyboard II. It
implements the useful parts of Lenovo's Windows control-panel software without
drivers or third-party dependencies.

## Features

- Hardware pointer sensitivity (1–9) over USB and Bluetooth
- ThinkPad Preferred Scrolling with the middle button, vertical and horizontal
- F12 ★ action: open files/apps, open a URL, or type saved text
- Fn Lock, plus the keyboard's Lenovo hotkeys mapped to macOS equivalents
- Device-only modifier remaps (Left Opt ↔ Left Cmd) that leave other keyboards alone
- Right Option shortcut with per-app overrides (e.g. ⌃Space or F18 for input sources)
- Optional middle-click blocking and in-app update checks

Details: [features and settings](docs/features.md).

## Requirements

- macOS 12 or newer
- ThinkPad TrackPoint Keyboard II (USB receiver `17EF:60EE` or Bluetooth `17EF:60E1`);
  the Compact keyboard is [experimental](docs/supported-models.md)
- Xcode Command Line Tools (`xcode-select --install`)

## Install

Homebrew:

```bash
brew tap hoyaaaa/trackpointd https://github.com/hoyaaaa/trackpoint-daemon-macos
brew install hoyaaaa/trackpointd/trackpointd
trackpointd
```

Or from source:

```bash
git clone https://github.com/hoyaaaa/trackpoint-daemon-macos.git
cd trackpoint-daemon-macos
bash install.sh
```

Use one installation method at a time. Then open **Settings… → Permissions**
from the menu bar icon and allow **Accessibility** and **Input Monitoring**.
If you use Karabiner-Elements, turn off **Modify events** for this keyboard.

Upgrades, local code signing, permission troubleshooting and uninstalling
(`bash uninstall.sh`) are covered in [installation](docs/installation.md).

## Documentation

- [Installation, updates and signing](docs/installation.md)
- [Features and settings](docs/features.md)
- [Supported models](docs/supported-models.md)
- [How it works](docs/how-it-works.md)
- [Development and tests](docs/development.md)
- [Changelog](CHANGELOG.md) · [Releasing](RELEASING.md)

## Contributing

Feature additions and behavior changes (including bug fixes) must include
automated tests, and `bash scripts/test.sh` must pass. See
[CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT © [hoyaaaa](https://github.com/hoyaaaa)

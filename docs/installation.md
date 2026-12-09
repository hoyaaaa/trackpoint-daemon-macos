# Installation, updates and signing

## Homebrew

This repository is also a custom Homebrew tap:

```bash
brew tap hoyaaaa/trackpointd https://github.com/hoyaaaa/trackpoint-daemon-macos
brew install hoyaaaa/trackpointd/trackpointd
trackpointd
```

Upgrade:

```bash
brew update && brew upgrade hoyaaaa/trackpointd/trackpointd
trackpointd
```

`--HEAD` explicitly selects development builds instead of the stable Release.
Quit TrackPointD before upgrading; use `trackpointd` to reopen afterward.
Homebrew builds locally and does not register Login Items or grant permissions.
Use one installation method at a time. Ad-hoc signatures can require privacy
permission approval again after an upgrade.

## In-app updates

The menu's **Check for Updates…** compares the running version with GitHub's
latest published stable Release and shows its patch notes inside the app.
For Homebrew installations, **Upgrade and Reopen** refreshes only the official
TrackPointD tap, runs the existing local brew and shows progress, verifies the
installed version/signature and reopens the app. TrackPointD enhancements pause
during installation; preferences are preserved. An error shows details and
restores the previous enabled/paused state. If a release has not reached the
brew formula yet, installation waits for a later try.

Source installations can use **Release Page** instead. Checks remain manual;
release notes render headings, lists, emphasis and code locally. Remote images,
HTML and active links are not loaded or executed. See
[CHANGELOG.md](../CHANGELOG.md) for patch notes and
[RELEASING.md](../RELEASING.md) for versioning, release publication and package
promotion.

## From source

```bash
git clone https://github.com/hoyaaaa/trackpoint-daemon-macos.git
cd trackpoint-daemon-macos
bash install.sh --check   # build and verify without installing
bash install.sh
```

The installer builds a separate app, runs its protocol self-test, signs and
verifies it, and only then replaces the installed copy. A failed upgrade rolls
back to the previous app.

The installer uses the same automatic local signing setup as Homebrew. Set
`TRACKPOINTD_SIGN_IDENTITY` to a specific signing identity to override it, or `-`
for an explicitly ad-hoc build. `--check` builds and verifies without installing;
it can still create a signing identity unless you explicitly choose `-`.

This script is for building on the Mac that will run the app. A prebuilt app
for public GitHub Releases must additionally use a Developer ID Application
certificate, hardened runtime, Apple notarization, and stapling in the release
pipeline; a local Apple Development signature is not a public distribution
signature.

## Local signing identity

Homebrew source builds and `install.sh` automatically create a dedicated
`TrackPointD Local Code Signing` certificate in the login keychain on first use,
then reuse that certificate and private key on subsequent builds. Homebrew builds
in isolation; the `trackpointd` launcher and in-app updater sign the installed
bundle afterward, outside Homebrew's build and post-install sandbox. Run
`trackpointd` once after a manual brew install/upgrade before opening the app
bundle directly or adding it to Login Items. No paid Apple Developer
subscription or additional dependency is needed. macOS may ask you to unlock the
login keychain or approve `/usr/bin/codesign` using the key. This is local
signing, not Developer ID distribution or notarization.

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

## Permissions

TrackPointD needs:

1. **System Settings → Privacy & Security → Accessibility → TrackPointD**
2. **System Settings → Privacy & Security → Input Monitoring → TrackPointD**

In **Settings → Permissions**, click the button beside each permission. A small
helper window stays below the macOS settings window: drag its TrackPointD icon
into the permission list, then turn it on. The icon points to the running
`.app`, including Homebrew's current version. Use **Show in Finder** or the
settings pane's **+** button if dragging is unavailable. The helper closes after
approval or when either settings window is closed.

If TrackPointD is enabled in macOS but still not allowed in the app, remove its
old entry with **−**, then drag the current app into the list again. This can be
necessary after an ad-hoc upgrade; switching the old entry on does not replace
its signing identity. Follow any macOS request to reopen the app. Only you can
approve access. The helper does not change TCC or prevent macOS from requiring
approval again after an ad-hoc-signed upgrade.

If an existing permission stops working after a new build, toggle TrackPointD
off and on in that pane. The installer does not erase TCC permissions.

## Karabiner-Elements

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

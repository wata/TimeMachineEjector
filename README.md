# TimeMachineEjector

<img src="assets/icon.png" width="128" height="128" alt="TimeMachineEjector icon">

A simple Mac menu bar app that automatically ejects your Time Machine backup disk when a backup finishes.

If you leave an external backup disk connected, you have to remember to eject it before unplugging. TimeMachineEjector watches Time Machine and ejects the disk once the backup and its cleanup are done, so you can unplug it any time.

**[Download the latest version](https://github.com/wata/TimeMachineEjector/releases/latest)** — signed and notarized, with automatic updates.

No more of this:

<img src="screenshots/disk-not-ejected.png" width="354" alt="Disk Not Ejected Properly notification">

The disk stays connected while ejected. Scheduled backups keep running on Time Machine's own schedule: when a backup is due, TimeMachineEjector mounts the disk and starts it. You can also choose **Back Up Now** from the menu bar. Either way, the disk is ejected again when the backup finishes.

![Screenshot 1](screenshots/screenshot-1.png)

## Features

- **Ejects after the backup is really done**: it waits until Time Machine reports it is no longer running, so the cleanup after the copy isn't cut short.
- **Scheduled backups keep running**: Time Machine doesn't mount an ejected disk by itself, so TimeMachineEjector mounts it when a backup is due, following the frequency set in Time Machine settings. Nothing happens if automatic backups are off.
- **Back Up Now from the menu bar**: mounts the ejected disk and starts a backup.
- **Status at a glance**: the menu shows whether the disk is connected, ejected, or backing up, with progress, and when the latest backup was. The menu bar icon (a disk) gets a Time Machine badge while a backup is running, so you can tell when not to unplug the disk.
- **Disable** it from the menu when you want to keep the disk mounted.
- **Encrypted backup volumes**: if the Time Machine volume is an encrypted APFS volume that is locked, it is unlocked with the passphrase saved in your login keychain (for example with “Remember this password in my keychain” when mounting it in Disk Utility), then mounted for the backup. macOS may ask once to allow the app to access that keychain item; choose **Always Allow** so future backups can unlock it unattended.
- Launch at Login, and automatic updates.

## Requirements

macOS 13 or later.

## Usage

Download the latest pre-built application binary from Releases page and move it to `/Applications`. TimeMachineEjector checks for updates automatically, and you can also choose Check for Updates… from its menu.

Or install it with [Homebrew](https://brew.sh):

```sh
brew install --cask wata/tap/timemachineejector
```

Open it once and turn on Launch at Login from the menu bar icon. There is nothing else to set up; it works with the backup disk you already use in Time Machine.

The disk is unmounted, not powered off, so it can be mounted again for the next backup. Other volumes on the same disk are unmounted too, just like ejecting it in Finder.

### Encrypted backup volumes

If your Time Machine volume is an encrypted APFS volume, you can let TimeMachineEjector unlock it automatically. Unlock it once in Disk Utility or Finder with **Remember this password in my keychain** checked, so the passphrase is stored as a generic password in your login keychain (`service` and `account` set to the volume UUID). When a backup is due or you choose **Back Up Now**, a plain `diskutil mount` fails for a locked volume and TimeMachineEjector then runs `diskutil apfs unlockVolume <volume UUID> -stdinpassphrase`, passing the passphrase bytes through stdin so binary passphrases (including NUL bytes) are not truncated.

The app reads the keychain item directly with `SecItemCopyMatching` (Security.framework) and uses the returned `Data` verbatim — no hex decoding, so printable passphrases such as `12345678` or `deadbeef` are sent exactly as typed. Because the app itself accesses the keychain, macOS may show a permission dialog on the first unlock; choose **Always Allow** to grant access to this app (granting access to `/usr/bin/security` instead would let other processes read the password). Volume names are not used to look up keychain items, since names are not unique across disks.

The passphrase is never written to logs or passed on the command line.

### When can I unplug the disk?

Any time the menu shows **Ejected**. While the menu bar icon has a Time Machine badge, a backup is running, so wait until it shows Ejected.

## Development

- `./scripts/install.sh` builds a Release build and replaces `/Applications/TimeMachineEjector.app` with it (`--no-launch` to skip launching).
- `./scripts/release.sh <version> [--notes <file>]` bumps the version, builds a zip, updates `appcast.xml`, and publishes a GitHub Release. Use `--no-publish` to stop before committing.

## License

MIT

<p align="center"><img src="docs/icon/icon.png" width="160" alt=""></p>

# Adeona

> Keeps your Mac's tunnel on the best connection, and brings it home.

*English · [Français](README.fr.md)*

A macOS menu-bar app that shows at a glance how well each of the Mac's connections is doing
(Ethernet, Wi-Fi, iPhone, mobile router) and routes traffic through a WireGuard tunnel **pinned to
the connection you choose**. When that connection weakens, the tunnel moves to another one without
dropping open sessions; when the usual connection comes back, it returns to it.

Adeona is the Roman goddess who brings travellers safely home. The app was called NetHealth
until December 2026.

Status: **in daily use** on macOS. Architecture: [`docs/architecture.md`](docs/architecture.md).
The interface is in English and French: it follows the language of macOS, or the one chosen for
Adeona in System Settings › General › Language & Region › Applications. The code, its comments
and the design notes are in French.

## What it does

- **Embedded WireGuard tunnel** (system extension), pinned to one interface and re-pinned live:
  a switch takes under a second, and an SSH or video session keeps going.
- **Automatic failover** along an adjustable order (by default Ethernet › Wi-Fi › iPhone ›
  mobile router), checked after each switch and rolled back if traffic does not flow.
- **Fast return**: when a free connection reappears while the tunnel is on a metered one, three
  closely spaced measurements are enough, so the tunnel returns in 6 to 15 s instead of 1 to
  2 minutes. An iPhone hotspot, which macOS reports as expensive, is never mistaken for ordinary Wi-Fi.
- **Notifications**: failover to a metered connection (time-sensitive, so it gets through Focus
  modes), return, relay unreachable, tunnel down (only after 10 s, so a simple network change
  does not raise an alert).
- **Home recognition**: at home — proven by a certificate, not just by the address — local
  traffic goes direct instead of through the hub. Its display name is a setting (“Maison” by default).
- **Travel mode**: DNS goes through the hub as well, on networks you do not control.
- Speed tests, statistics, an event log, three icon styles.

## What you need

- a Mac running macOS 15 or later, with Xcode 27.2 or later;
- an **Apple developer account**: a system extension must be signed;
- **your own WireGuard hub** (a server reachable from the Internet) and its configuration file
  for the Mac;
- optional: a server at home for the “I am at home” proof (TLS), and network probes that
  publish their measurements over MQTT.

## Build

Two Homebrew tools are needed.

```sh
brew install xcodegen go                 # go builds the WireGuard part (wireguard-go)
spike/scripts/bootstrap-vendor.sh        # patched WireGuard forks → spike/vendor (not versioned)
cp app/Config/Developer.xcconfig.template app/Config/Developer.xcconfig
#   then set ADEONA_TEAM (your team id) and ADEONA_BUNDLE_ID (the app identifier)
cd app && xcodegen generate              # produces Adeona.xcodeproj (not versioned)
open Adeona.xcodeproj                 # scheme Adeona, My Mac
```

The app identifier (`ADEONA_BUNDLE_ID`, in a domain of your own) also gives the extension's
(`<identifier>.tunnel`). Do not change it once the app is installed: to macOS, a different
identifier is a different app. Without `Developer.xcconfig`, the app builds as
`org.example.adeona` with no team, for tests and compilation.

The forks are rebuilt from the official WireGuard repositories, at the versions pinned in
`spike/vendor.lock`, and the patches in `spike/patches/` are applied to them
(see [`docs/wireguard-patch.md`](docs/wireguard-patch.md)).

Logic tests (failover, monitoring, profile, interface texts):

```sh
cd AdeonaCore && swift test
```

Some `swift test` toolchains copy the string catalog without compiling it: the two
English-text tests detect this and skip themselves.
`xcodebuild test -scheme AdeonaCore -destination platform=macOS` (used by the CI) always
compiles it and runs them all.

## Install

A system extension can only be activated from `/Applications`. Build first (⌘B in Xcode:
`xcodegen` only generates the project), quit the running app, then remove the old copy: `ditto`
merges folders and would leave stale files inside the app.

```sh
osascript -e 'quit app "Adeona"'
rm -rf /Applications/Adeona.app
ditto "$(ls -td ~/Library/Developer/Xcode/DerivedData/Adeona-*/Build/Products/Debug/Adeona.app | head -1)" /Applications/Adeona.app
open /Applications/Adeona.app
```

`ls -td … | head -1` takes the most recent build, in case Xcode keeps several (one per copy of
the project). Without `quit`, `open` only brings the old instance to the front.

At launch the app activates its extension by itself; the first time, macOS asks you to allow it
in System Settings › General › Login Items & Extensions (the app reminds you in its menu). The
tunnel configuration (a WireGuard file for your hub) is imported in Settings › Tunnel.

⚠️ **macOS only replaces the extension when its build number changes.** Any change to
`app/Tunnel/`, to `app/Shared/` or to what the extension uses requires raising
`CURRENT_PROJECT_VERSION` in `app/Config/Shared.xcconfig`. At the next launch the app sees the
mismatch and replaces the extension itself; at the same version, it keeps it without
interrupting the tunnel.

## The site profile

What belongs to one installation (the home network, the hub, the probes) lives in a single file,
outside the repository: `~/Library/Application Support/Adeona/profile.conf`, in the same format
as WireGuard files.

```ini
[Home]
Subnet = 192.0.2.0/24            # the home network
Broker = 192.0.2.10:8883         # the server that proves you are at home…
BrokerName = home.example.org    # …and the name expected on its certificate

[Hub]
Network = 198.51.100.0/24        # the WireGuard hub's network
DNS = 198.51.100.1               # optional: without it, no travel mode

[Probes]                         # optional: external network probes
Broker = 192.0.2.10:8884
ServerName = 192.0.2.10
Identity = adeona-mac
Topics = probes
HomeSite = home                  # the home site in the probes' topics (default: home)
```

Settings › Profile shows the state of each section and creates the file from a fully commented
example. A missing section only turns off what depends on it; with no profile at all,
connections, failover and Internet speed tests still work. The app rereads the file by itself,
tunnel included.

## Footprint

Measured on an Apple silicon MacBook, tunnel up, all windows closed (Debug build): the app uses
about **1 % of one core** and **50 MB**, the extension about 1 % and 12 MB. With its windows
closed, the interface does not redraw: the remaining time goes to measurements.

## Layout

| Folder | Contents |
| --- | --- |
| `app/` | the menu-bar app and its tunnel extension (see [`app/README.md`](app/README.md), in French) |
| `AdeonaCore/` | the tested logic: guarded failover, monitoring, profile, interface state, texts |
| `docs/` | architecture, WireGuard patch, interface notes (in French) |
| `spike/` | the original measurement bench: scripts, WireGuard patches, `vendor.lock`, hub example |
| `.githooks/` | optional pre-push guard (see below) |

The app icon is an Icon Composer document, `app/App/AppIcon.icon`, designed by the author: a
house, and beneath it a path that forks. To change it, replace that folder and rebuild; Xcode
also derives the icon for macOS versions before 26. `docs/icon/icon.png`, shown at the top of
this page, is a render of it (`ictool`, bundled with Xcode's Icon Composer).

## Before pushing: the guard

`.githooks/pre-push` refuses a push whose tree contains an entry from a personal list
(addresses, host names, domain…). The list lives **outside the repository**, in
`~/.config/adeona/interdits` (one pattern per line, `#` for comments): versioning it would
publish what it protects. Without a list, the hook does nothing.

```sh
git config core.hooksPath .githooks
```

License: AGPL-3.0-or-later. The patches to wireguard-go and wireguard-apple stay under the MIT
license, like their upstream projects.

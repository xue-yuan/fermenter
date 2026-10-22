# Fermenter

A macOS menu bar app for managing Homebrew services (`brew services`).

- **Menu bar**: every service at a glance with status, port, CPU, memory and uptime. Toggle, restart or Start/Stop All in one click. Optionally shows the running count next to the icon, which turns into a red warning when a service fails.
- **Dashboard**: per-service live stats, a fast log console (follows rotation/truncation, level filter, search, ⌘F) and a configuration editor.
- **Accurate memory**: multi-process services (PostgreSQL, nginx, …) are measured with Apple's `footprint` tool, so shared memory is counted once instead of once per process.
- **Config editor**: line numbers and syntax highlighting for nginx, Apache, INI/my.cnf, YAML, TOML and Caddyfile. It finds the files a service really loads (plist arguments, `etc/`, and `include` directives for nginx, Apache, PostgreSQL, MySQL/MariaDB, Redis, dnsmasq), backs up the previous version on every save, warns if the file changed on disk, and runs `nginx -t` / `apachectl -t` before *Save & Restart*. Unsaved edits survive closing the window; quitting asks first.
- **Notifications** when a service crashes, stops unexpectedly or is restarted by launchd, each type switchable. Repeated restarts become one "keeps crashing" alert.
- **Root services** (`sudo brew services`) show real PID, ports, CPU and memory without running Fermenter as root, and can be controlled through the standard macOS administrator prompt.
- **Lightweight**: change detection uses `launchctl` (milliseconds) and libproc instead of running `brew`/`lsof` on every poll, and it polls less often while no window is open.

Requires macOS 14 or later and [Homebrew](https://brew.sh).

## Install

```sh
scripts/build-app.sh --install    # builds build/Fermenter.app and copies it to ~/Applications
```

Open `~/Applications/Fermenter.app`, then enable **Launch Fermenter at login** in Settings (⌘,).

The script also writes `build/Fermenter-<version>.zip`. The app is ad-hoc signed, which is fine on your own Mac. Other Macs will block it unless it's signed with an Apple Developer ID and notarized, which the script does when given credentials:

```sh
xcrun notarytool store-credentials fermenter-notary \
    --apple-id you@example.com --team-id TEAMID --password <app-specific-password>
CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE=fermenter-notary scripts/build-app.sh
```

Without a Developer ID, others can build from source with the same script; locally built apps aren't quarantined.

## Development

```sh
swift run      # runs unbundled; notifications and launch-at-login are disabled
swift test
```

| Path | Contents |
| --- | --- |
| `Sources/Fermenter/Services` | `brew`/`launchctl` wrappers, libproc inspection, log tailing, config discovery and saving |
| `Sources/Fermenter/UI` | SwiftUI views (menu bar, dashboard, log console, config editor, settings) |
| `Sources/Fermenter/App` | Notifications, login item, window/activation routing |
| `Support/Info.plist` | Bundle metadata used by `scripts/build-app.sh` |

## Where things are stored

- Settings: `defaults read io.github.xue-yuan.fermenter`
- Config backups (last 20 per file, mode 0600): `~/Library/Application Support/Fermenter/Backups/`

## License

MIT

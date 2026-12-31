# Autodim-Plus

A tiny macOS menu bar app that turns off the displays you are not using and wakes them the moment you need them.

<img src="docs/icon.png" width="320" alt="Autodim-Plus menu bar icons: active and paused">

I work on a big external monitor with a MacBook next to it. Most of the day the MacBook's screen shows nothing but the wallpaper or an inbox, yet macOS can only put *all* displays to sleep at once. Autodim-Plus gives every display its own idle timer.

## What it does

- **Dims a display after a period of inactivity on that display** (1–30 min, default 3). Working on another screen doesn't count.
- **Wakes it instantly** when the cursor enters it, when you type in a window that sits on it, or when a window on it becomes active (an app opens, or you switch to it).
- **Optionally wakes it when new mail arrives** in Apple Mail (if a Mail window is on that display), then dims it again after the timeout.
- **Pause** for 15 min – 2 h or until resumed, and **Dim now**.
- **Choose the dim level**, from 100% (default) down to 50%.
- **Choose which displays are managed.** By default only the built-in display is.
- Windows stay where they are and the display arrangement doesn't change — nothing is disconnected, so the other screens never flicker.
- English and Polish interface (follows the system language).

### How a display is "turned off"

| Display | Method |
| --- | --- |
| Built-in (and others with software-controllable backlight) | Brightness is faded down by the chosen dim level (100% switches the backlight off). Your previous brightness is restored on wake. |
| Everything else (external monitors, Sidecar) | A black window covers the screen, with the dim level as its opacity. At 100% on an OLED panel the pixels are off, so this also protects against burn-in. |

Safety nets: nothing is ever dimmed when only one display is active, brightness is restored when the app quits or you log out, brightness you raise by hand on a dimmed display is kept when activity wakes it (but may be reset after sleep or unlock), and the display under the cursor is left alone while an app is preventing display sleep (video playback, calls).

## Install

Requires macOS 13 or later and the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone --depth=1 https://github.com/amithm7/autodim-plus.git
cd autodim-plus
./build.sh && open ~/Applications/Autodim-Plus.app
cd ../
rm -rf ./autodim-plus
```

`build.sh` compiles the single Swift file, assembles `Autodim-Plus.app` in `~/Applications` (pass another directory as the first argument if you prefer) and ad-hoc signs it. There is no prebuilt download on purpose: an un-notarized app downloaded from the internet would be blocked by Gatekeeper, while one you build yourself just runs.

Then open the menu bar icon and tick **Launch at login** if you want it to start automatically. This writes a LaunchAgent to `~/Library/LaunchAgents/fyi.amo.autodim-plus.plist`, which takes effect from the next login.

### Upgrading from Autodim

Autodim-Plus has its own identifier, so it installs as a separate app with default settings. Quit the old Autodim from its menu, then remove it so the two don't both run:

```bash
rm -rf ~/Applications/Autodim.app ~/Library/LaunchAgents/com.patrykborysiuk.autodim.plist ~/Library/Logs/autodim.log
defaults delete com.patrykborysiuk.autodim
```

Then choose your settings again and tick **Launch at login** if you want it. If you use wake on new mail, macOS asks for permission again.

## Permissions

None for the core functionality.

**Wake on new mail** is off by default. When you enable it, macOS asks once whether Autodim-Plus may control Mail — it only ever asks Mail for `unread count of inbox`, every 10 seconds, and only while a display is dimmed. You can revoke this in System Settings → Privacy & Security → Automation.

## Good to know

- Backlight control uses the private `DisplayServices` framework (the same calls the brightness keys end up in). It may break in a future macOS release; if it becomes unavailable, Autodim-Plus falls back to the black overlay.
- Developed and tested on an Apple Silicon MacBook Pro with macOS 27 and an external OLED monitor. Other setups should work but haven't been tried.
- Only Apple Mail is supported for the new-mail wake-up. Reading the Dock badge of arbitrary mail clients is no longer possible without extra permissions.
- Settings live in `defaults read fyi.amo.autodim-plus`, the log in `~/Library/Logs/autodim-plus/app.log` (also reachable from the menu). Past 250 KB it is renamed to `app.old.log`, replacing the previous one. Error output goes to `error.log` in the same folder, rotated the same way at launch.

## Uninstall

Quit Autodim-Plus from its menu, then:

```sh
# remove app and its launch-at-login integration
rm -rf ~/Applications/Autodim-Plus.app ~/Library/LaunchAgents/fyi.amo.autodim-plus.plist
# remove app logs
rm -rf ~/Library/Logs/autodim-plus
# remove app preferences / settings
defaults delete fyi.amo.autodim-plus
```

## License

[MIT](LICENSE)

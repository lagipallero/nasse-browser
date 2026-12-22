# nasse-browser for Linux

The Linux version of nasse-browser: browse and transfer files on a WebDAV NAS, built on
[rclone](https://rclone.org). It's written in Python with Qt 6 (PySide6) and works on GNOME, KDE and
other desktops, on X11 and Wayland.

## Install

Requirements:
- Python 3.9 or newer.
- rclone. Version 1.70 or newer is needed for streaming to a media player and resumable downloads.
- Qt 6 for Python (PySide6). The installer fetches it if your distribution doesn't provide it.

```sh
tar xzf nasse-browser-linux.tar.gz
cd nasse-browser-linux
./install.sh
```

The installer works for your user only and needs no root. It uses your distribution's PySide6 if it's 6.5 or
newer. Otherwise it creates a private Python environment and downloads PySide6 (about 200 MB, once).
It adds **nasse-browser** to your applications menu and a `nasse-browser` command in `~/.local/bin`.

To install the dependencies with your package manager:

| | rclone | Qt (optional) | keyring tool (optional) | X11 library Qt needs |
|---|---|---|---|---|
| Debian / Ubuntu | `sudo apt install rclone` | `python3-pyside6.qtwidgets` | `libsecret-tools` | `libxcb-cursor0` |
| Fedora | `sudo dnf install rclone` | `python3-pyside6` | `libsecret` | `xcb-util-cursor` |
| Arch | `sudo pacman -S rclone` | `pyside6` | `libsecret` | `xcb-util-cursor` |

Distribution rclone packages can be old. To get the latest version: `sudo -v; curl https://rclone.org/install.sh | sudo bash`.

To run it without installing: `python3 -m nasse_browser` in this folder (with PySide6 installed).

To uninstall: `./uninstall.sh`. Add `--purge` to also remove settings, the log and the saved password.

## Features

The features match the Mac version:

- **Browser:** a sortable tree (Name, Date Modified, Size, Kind) that loads folders as you open them.
  The status bar shows details of the selection. The toolbar's live status shows the server's nickname
  and its response time, checked every 5 seconds. It turns red ("offline") when the NAS stops answering.
  Click it for details and Reconnect.
- **Drag & drop:**
  - Drag items onto a folder to move them on the server (hold Ctrl to copy).
  - Drag files or folders from your file manager to upload them.
- **Keys:** Enter opens, F2 renames, Delete deletes, F5 refreshes. Typing filters the list (quick search),
  and Enter in the filter searches the whole NAS. Right-click for more, including expanding or
  collapsing a folder and all its subfolders.
- **Opening files:** files stream to a media player (VLC, mpv, Celluloid… detected automatically, or set
  your own command), so seeking works without downloading. **Open with Default App** downloads the file
  first, then opens it in your desktop's app for that type.
- **Deep Search** (Ctrl+Shift+F): searches every folder on the NAS by name, with Search folders and
  Search files checkboxes. Click a result to show it in the browser.
- **Transfers** (Ctrl+Shift+T): live progress (two decimals), speed, time left and file counts, with Stop and Resume.
  - **File downloads** continue from the exact byte where they stopped. The app checks the file hasn't
    changed on the NAS in the meantime.
  - **Folder transfers** skip files already done.
  - **Lost connection:** when the NAS stops answering, stalled transfers wait and resume automatically
    when it's back.
  - Downloading the same file again after a restart continues its partial file.
- **Connecting:** a splash screen shows while connecting. If it fails, the splash shows why, with Try Again,
  Settings… and Show Browser. The app keeps retrying every 10 seconds when it's a network problem
  (for example, a VPN that's down).
- **Settings** (Ctrl+,):
  - Server: nickname, address, port, path, server type, login, self-signed certificates.
  - Read-only mode: every write asks for its own confirmation.
  - The player command, the hidden-name patterns (default `.*, #*`) and the quick-search switch.
  - Download folder, parallel transfers, and hiding move/rename operations.
- **Log** (Ctrl+Shift+L): rclone's messages, server errors, connection changes and transfers.
  Filter, copy or save it. It is also written to `~/.local/state/nasse-browser/nasse-browser.log`.

## Where things are stored

| What | Where |
|---|---|
| Settings | `~/.config/nasse-browser/nasse-browser.conf` |
| Password | your desktop keyring through `secret-tool` (GNOME Keyring, KWallet, KeePassXC…). Without `secret-tool`, `~/.config/nasse-browser/password`, readable only by you, which is how rclone itself stores passwords. |
| Log | `~/.local/state/nasse-browser/` |
| Files opened with the default app | `~/.cache/nasse-browser/opened/` (removed after a day) |

The app runs its own `rclone rcd` on 127.0.0.1 with random credentials and an in-memory config.
It never reads or changes your `~/.config/rclone/rclone.conf`. On Linux, rclone is stopped
automatically even if the app crashes.

## Differences from the Mac version

- **No drag-out:** dragging items *out* to the file manager isn't supported; use Download or Download To… (Ctrl+Shift+D).
- **Uploading through dialogs:** the upload dialog picks either files (Ctrl+U) or one folder (Ctrl+Shift+U).
  Dragging from the file manager can mix both.
- **Closing quits:** closing the browser window quits the app, as is usual on Linux. It asks first if transfers are running.

## Troubleshooting

- **"Could not load the Qt platform plugin xcb":** install `libxcb-cursor0` (Debian/Ubuntu) or `xcb-util-cursor` (Fedora/Arch).
- **"rclone was not found":** install rclone (see above) or put the binary in `~/.local/bin`.
- **"This rclone can't stream":** your rclone is older than 1.70. Downloads still work, but without byte-level resume.
- Start it from a terminal (`nasse-browser`) to see any error output.

# nasse-browser for Linux

The Linux version of nasse-browser: browse and transfer files on a WebDAV NAS, built on
[rclone](https://rclone.org). It's written in Python with Qt 6 (PySide6) and works on GNOME, KDE and
other desktops, on X11 and Wayland.

## Install

Requirements:
- Python 3.9 or newer.
- rclone 1.70 or newer. **The installer downloads it if it's missing or too old** (see below).
- Qt 6 for Python (PySide6). The installer fetches it if your distribution doesn't provide it.

```sh
tar xzf nasse-browser-linux.tar.gz
cd nasse-browser-linux
./install.sh
```

The installer works for your user only and needs no root. It uses your distribution's PySide6 if it's 6.5 or
newer. Otherwise it creates a private Python environment and downloads PySide6 (about 200 MB, once).
It adds **nasse-browser** to your applications menu and a `nasse-browser` command in `~/.local/bin`.

**rclone:** if rclone isn't installed, or is older than 1.70 (Debian 12 ships 1.60, for example), the installer
downloads the official build from rclone.org for your processor (64-bit Intel/AMD, ARM64, 32-bit ARM or 32-bit
Intel). It checks the download against rclone's published SHA-256 checksum and makes sure it runs, then keeps it
in `~/.local/share/nasse-browser/bin/`. Only nasse-browser uses that copy; any rclone your system has is left alone.
To fetch the latest rclone later, run `./install.sh --update-rclone`. To use only your package manager's rclone,
run `./install.sh --no-rclone-download`.

To install the dependencies with your package manager:

| | rclone | Qt (optional) | keyring tool (optional) | X11 library Qt needs |
|---|---|---|---|---|
| Debian / Ubuntu | `sudo apt install rclone` | `python3-pyside6.qtwidgets` | `libsecret-tools` | `libxcb-cursor0` |
| Fedora | `sudo dnf install rclone` | `python3-pyside6` | `libsecret` | `xcb-util-cursor` |
| Arch | `sudo pacman -S rclone` | `pyside6` | `libsecret` | `xcb-util-cursor` |

Some distributions split Qt for Python into many packages. The app then also uses these if they're installed: QtPdf and
QtPdfWidgets (previews of PDFs), QtMultimedia and QtMultimediaWidgets (previews of videos and music). On Debian, for example,
they are `python3-pyside6.qtpdfwidgets` and `python3-pyside6.qtmultimediawidgets`. `./install.sh --venv` gets all of them.

You don't need to install rclone yourself; the table is for people who prefer their package manager's version.

To run it without installing: `python3 -m nasse_browser` in this folder (with PySide6 installed).

To uninstall: `./uninstall.sh`. Add `--purge` to also remove settings, the log and the saved passwords.

To update: **Help → Check for Updates…** finds the newest version on GitHub, checks the download against the checksum that
GitHub gives, and runs its `install.sh`. (This works if you installed the app with `install.sh`.)

## Features

The features match the Mac version:

- **Browser:** a sortable tree (Name, Date Modified, Size, Kind) that loads folders as you open them.
  The status bar shows details of the selection. The toolbar's live status shows your username, the server's nickname
  and its response time, checked every 5 seconds. It turns red ("offline") when the NAS stops answering.
  Click it for details: the server and its free space, the VPN, and Synology Drive. **Reconnect** is in the toolbar.
- **Preview:** Space shows the selected image, text, PDF, video or music file; the arrow keys go to the next one. The file is
  downloaded to a temporary folder first, up to 100 MB (Settings → Browser).
- **Hidden folders:** right-click → Hide Folder. **View → Show Hidden Items** (Ctrl+Shift+.) shows them again.
- **Folder sizes:** right-click → Get Folder Size. The app remembers it and updates it after your transfers.
- **Merge folders:** when a folder is already there, **Merge** copies only the missing files, and then checks that all of them
  are there. **Replace** also overwrites the ones that are there. Nothing is deleted.
- **Names with ä, ö, é…:** these can be stored in two ways that look the same, and most servers take them for different
  names. Files are always copied into the folder that's there already, however its name is stored, and new names on the
  server are written the standard way.
- **Symbolic links** on your computer are skipped. **Follow symbolic links** (Settings → Transfers, experimental) follows one
  that you upload or compare yourself, or merge a download into. Links inside folders are always skipped.
- **Verify:** after copying a folder, the app checks that every file is there. With a Synology NAS it can also compare MD5
  checksums after each transfer (Settings → Compare & Verify; off by default).
- **Compare & Verify…** (right-click): compares a file or folder with one on this computer, and copies what's missing or different,
  one by one or all at once.
- **Sharing** (Synology NAS with Synology Drive): right-click → Share… makes a public link. A link symbol marks what is shared;
  click it to copy the link. 2-factor login works too (Settings → Sharing).
- **Export and import settings** (Edit menu): in one file that the Mac version reads too. The `.ovpn` file and the passwords are only
  included if you tick them, and are encrypted with a password.
- **Drag & drop:**
  - Drag items onto a folder to move them on the server (hold Ctrl to copy).
  - Drag files or folders from your file manager (Files, Dolphin, Thunar, Nemo…) onto a folder in the list to
    upload them there. Drop on a file to upload next to it, or on empty space for the top folder. Dropped files
    are always *copied*, even if you hold Shift: your originals are never moved or deleted.
  - Drag items out of the window and let go anywhere else (desktop, file manager) to download them to
    your download folder. This can be turned off in Settings → Transfers.
- **Keys:** Enter opens, F2 renames, Delete deletes, F5 refreshes. Typing filters the list with the search field in
  the toolbar (quick search), and Enter in it searches the whole server (Deep Search; a space matches any one character, so
  "you can" also finds "you.can"). Right-click for more, including expanding or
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
  - **Streams** to a media player are listed too, with a moving yellow bar. **End** cuts the stream off;
    **Reset** drops its connection, and the player reconnects and continues where it was.
  - **Lost connection:** when the NAS stops answering, stalled transfers wait and resume automatically
    when it's back.
  - Downloading the same file again after a restart continues its partial file.
- **Connecting:** a splash screen shows while connecting. If it fails, the splash shows why, with Try Again,
  Settings… and Show Browser. The app keeps retrying every 10 seconds when it's a network problem
  (for example, a VPN that's down).
- **Settings** (Ctrl+,):
  - Server: nickname, address, port, path, server type, login, self-signed certificates.
  - Read-only mode: nothing on the server can be deleted, renamed, moved, copied or replaced. New files can still be
    uploaded, after a confirmation.
  - The player command, the hidden-name patterns (default `.*, #*`) and the quick-search switch.
  - Download folder, parallel transfers, and hiding move/rename operations.
- **Log** (Ctrl+Shift+L): rclone's messages, server errors, connection changes and transfers.
  Filter, copy or save it. It is also written to `~/.local/state/nasse-browser/nasse-browser.log`.

## OpenVPN

nasse-browser can connect an OpenVPN tunnel before the NAS (Settings → VPN):

1. Choose your `.ovpn` file. Certificate and key files it refers to are read from the same folder and embedded.
   Enter the VPN login if it needs one (it's kept in your keyring), or tick **Use the same username and password
   as the server login**.
2. Click **Set Up VPN Helper…** once and enter your password in the system dialog (pkexec). This installs
   openvpn with your package manager if it's missing, installs a small helper owned by root
   (`/usr/local/libexec/nasse-browser/vpn-helper`), and adds a sudoers rule (`/etc/sudoers.d/nasse-browser`,
   checked with `visudo`) that lets only your account run exactly `vpn-helper check|connect|disconnect`.
3. Turn on **Connect to a VPN before connecting to the NAS**: **Always**, or **Only when the NAS can't be
   reached without it**.

The connection status (click it in the toolbar) shows separate VPN and NAS sections, with Connect/Disconnect VPN. A 🔒 shows
while the VPN is up.

**Security:** the helper refuses configs that would run scripts, load plugins or read or write files. It runs the
system's root-owned openvpn with `--script-security 1` and a management socket only your user may use. The VPN
login is passed through that socket, never written to a file. If a config doesn't check the VPN server's
identity, the import offers to add `verify-x509-name` with the server's host name. **Known limitation:** VPN-pushed DNS servers aren't
applied, so reach the NAS by IP address.

## Where things are stored

| What | Where |
|---|---|
| Settings | `~/.config/nasse-browser/nasse-browser.conf` |
| Password | your desktop keyring through `secret-tool` (GNOME Keyring, KWallet, KeePassXC…). Without `secret-tool`, `~/.config/nasse-browser/password`, readable only by you, which is how rclone itself stores passwords. |
| Log, folder sizes | `~/.local/state/nasse-browser/` |
| Files opened with the default app | `~/.cache/nasse-browser/opened/` (removed after a day) |

The app runs its own `rclone rcd` on 127.0.0.1 with random credentials and an in-memory config.
It never reads or changes your `~/.config/rclone/rclone.conf`. On Linux, rclone is stopped
automatically even if the app crashes.

## Differences from the Mac version

- **Drag-out goes to the download folder:** on the Mac, dragging items out to Finder saves them where you drop them.
  Linux has no common way to hand a not-yet-downloaded file to a file manager (the old XDS method doesn't work on
  Wayland), so dropping outside the window downloads to your download folder instead. To choose a folder, use
  Download To… (Ctrl+Shift+D). Pressing Esc while dragging outside the window also counts as a drop.
- **Uploading through dialogs:** the upload dialog picks either files (Ctrl+U) or one folder (Ctrl+Shift+U).
  Dragging from the file manager can mix both.
- **Exported settings** don't include the media player command, as importing a file shouldn't choose a program to run.
- **Updates** are checked with GitHub's checksum. The Mac version also checks that the app is signed by its maker.
- **Closing quits:** closing the browser window quits the app, as is usual on Linux. It asks first if transfers are running.

## Troubleshooting

- **"Could not load the Qt platform plugin xcb":** install `libxcb-cursor0` (Debian/Ubuntu) or `xcb-util-cursor` (Fedora/Arch).
- **"rclone was not found":** run `./install.sh --update-rclone`, or install rclone with your package manager.
- **"This rclone can't stream":** the rclone in use is older than 1.70. Run `./install.sh --update-rclone`.
- Start it from a terminal (`nasse-browser`) to see any error output.

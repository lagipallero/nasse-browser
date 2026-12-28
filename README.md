# nasse-browser

A small app for browsing and transferring files on a WebDAV NAS, built on [rclone](https://rclone.org).
This README covers the **macOS** app (Swift). The **Linux** version (Python + Qt 6) is in [`linux/`](linux/README.md):
build it with `./build-linux.sh`, which writes `build/nasse-browser-linux.tar.gz`. Then run `./install.sh` from it on the Linux machine.

- **Browser window**: a Finder-style tree with sortable Name / Date Modified / Size / Kind columns.
  Folders load when you expand them. The status bar shows details of the selection.
  - Drag items onto a folder to move them on the server. Hold ⌥ to copy instead.
  - Drag files or folders from Finder into the window to upload them.
  - Drag items out to Finder to download them.
  - Double-click a file to download it. Press Return to rename. Press ⌘⌫ to delete. Right-click for more actions.
  - **Open in VLC** (right-click a file) streams it from the NAS, and seeking works. Settings → Browser can
    switch to another app (IINA, mpv, QuickTime…) or the system default app. **Open with Default App**
    downloads the file to a temporary folder first, then opens it.
  - **Live connection status** on the left of the toolbar shows the server and whether it is online, checked
    every 5 s. Click it for details (response time, speeds) and Reconnect.
  - **Search field** on the right of the toolbar (quick search): it filters the opened folders by name.
    Start typing in the list or press ⌘F to jump to it. ↓ moves to the results; Esc clears the filter.
  - **Deep search**: press Return in the search field, or press ⇧⌘F, to search
    the whole server in the Deep Search window. A space matches any one character, so "you can" also finds
    "you.can" and "you_can". The "Search folders" and "Search files" checkboxes choose which results show. Results appear as folders are scanned. Click a result to show it in the browser; double-click
    to switch to it.
  - Upload and download are in the File menu (⌘U, ⌘D, ⇧⌘D) and the right-click menu.
- **Splash screen** while connecting at launch (and when reconnecting).
- **Log window** (Window → Log, ⇧⌘L): rclone's own messages, errors from the server, connection changes,
  transfers and app errors. Filter, copy or save it.
- **Read-only mode** (Settings → Browser): files on the server can't be deleted, renamed, moved, copied or
  replaced, and folders can't be created. Uploading new files still works, after a confirmation with Cancel as the
  default button; items that already exist are skipped. A lock in the status bar shows it's on.
- **Transfers window** (⌥⌘L): live progress, speed, ETA and file counts for every upload, download and move,
  with Stop and Resume buttons. "Remove completed automatically" clears finished transfers from the list.
- **Settings** (⌘,): server address, port, path, server type, username, and password (stored in the Keychain).
  You can allow self-signed HTTPS certificates. Save & Connect closes Settings and returns to the browser.
  The Browser tab hides names that match patterns (by default `.*, #*`: dotfiles and `#recycle`).
  The Transfers tab sets the download folder and the number of parallel transfers.

## OpenVPN

nasse-browser can connect an OpenVPN tunnel before it connects to the NAS (Settings → VPN):

1. Install openvpn with Homebrew: `brew install openvpn`.
2. In Settings → VPN, choose your `.ovpn` file. Certificate and key files it refers to are read from the same
   folder and embedded. Enter the VPN login if it needs one (it's kept in the Keychain), or tick **Use the same
   username and password as the server login**.
3. Click **Set Up VPN Helper…** once and enter your password.
4. Turn on **Connect to a VPN before connecting to the NAS**. Choose **Always**, or **Only when the NAS can't be
   reached without it**, which skips the VPN at home or when another VPN client is already connected.

The connection status in the toolbar then has separate VPN and NAS sections: the VPN's state, address, server,
traffic and uptime, with Connect/Disconnect. A shield shows while the VPN is up. VPN messages go to the Log window.

**How the one-time setup works.** Creating a tunnel needs root.
- **What's installed:** the setup copies a small helper and a private copy of openvpn, with its libraries rewired
  to load only those copies, into `/Library/PrivilegedHelperTools/local.nasse-browser/`, owned by root.
- **Password-free use:** a sudoers rule in `/etc/sudoers.d/nasse-browser`, checked with `visudo`, lets only your
  account run exactly `vpn-helper check|connect|disconnect` without a password.
- **Config checks:** the helper refuses configs that would run scripts, load plugins or engines, or read or write
  files. DNS "up/down" scripts are removed when you import the config. It starts openvpn with
  `--script-security 1`, a clean environment (OpenSSL reads no config file and loads no extra modules), and a
  management socket only your user may use. Your VPN login travels over that socket, never to a file.
- **Server check:** if a config doesn't check the VPN server's identity, the import offers to add
  `verify-x509-name` with the server's host name.
- **Removing it:** Settings → VPN → Remove Helper….

**Known limitation:** without scripts, DNS servers pushed by the VPN aren't applied, so reach the NAS by IP
address or a name your normal DNS resolves.

## Resuming after a lost connection

When a transfer fails, the app checks whether the NAS can be reached. If it can't, the transfer
waits ("Connection lost…") and resumes on its own when the NAS is back. You can also press Resume on
any failed or stopped transfer.

- **File downloads** continue from the exact byte where they stopped. They are saved as `name.nassepart`
  until finished, then renamed.
- **Folder uploads, folder downloads and moves** re-run the rclone job, which skips files that are
  already complete. A file that was only partly transferred starts again.
- **Single-file uploads** start the file again from the beginning, because WebDAV has no way to add to a partly uploaded file.

The transfer list isn't saved, so a transfer can only be resumed while the app is still running.

## Download

Ready-made downloads for macOS (Apple Silicon and Intel) and Linux are on the
[Releases page](https://github.com/lagipallero/nasse-browser/releases). `./release.sh` builds them.

## Build

Requirements: macOS 14+, the Swift toolchain (the Xcode Command Line Tools are enough), and rclone (`brew install rclone`).

```sh
./build.sh            # → build/nasse-browser.app (copies rclone into the app bundle)
open build/nasse-browser.app
```

To build without copying rclone into the bundle, run `NO_RCLONE=1 ./build.sh`. The app then uses rclone from
`/opt/homebrew/bin`, `/usr/local/bin` or `PATH`.

## How it works

On launch the app starts a private `rclone rcd` (remote control daemon) on a random localhost port, with
random credentials passed in environment variables. The daemon uses an **in-memory config** (`--config ""`),
so the app never reads or changes your own `rclone.conf`. The WebDAV remote is created over the rc API
(`config/create`). The password is kept in the Keychain and handed to rclone only at runtime.

| Action | rclone rc call |
|---|---|
| List folder | `operations/list` |
| Upload / download file | `operations/copyfile` (async job) |
| Upload / download folder | `sync/copy` (async job; `.DS_Store` and `._*` files are skipped on upload) |
| Move / rename | `operations/movefile`, `sync/move` (server-side when the NAS supports it) |
| New folder / delete | `operations/mkdir`, `operations/deletefile`, `operations/purge` |
| Progress | `job/status` + `core/stats` per job group, polled twice a second |
| Stop transfer | `job/stop` |
| Download a single file, stream to VLC | `serve/start` (a local `rclone serve http` on 127.0.0.1 under a random secret path, with HTTP Range requests) |

Quitting the app stops rclone. If the app crashes, the leftover daemon is stopped at the next launch.

## Notes

- The password is kept in the login Keychain through Apple's `security` tool (entry "nasse-browser.webdav"). For apps
  without an Apple developer team ID, macOS ties ordinary Keychain entries to the exact build, so rebuilds asked again
  every time; an entry owned by the `security` tool doesn't have that problem. Trade-off: other programs running as you
  can read it with the same tool, much like rclone's own `rclone.conf`. `build.sh` still signs with a fixed local
  certificate (`scripts/make-signing-cert.sh`).
- On first connect to a LAN address, macOS may ask for Local Network permission.
- When an upload or move hits a name that already exists, you can choose Replace, Skip or Stop. A replaced folder is merged with the existing one.
  Downloads never overwrite: they get a name like “file 2.txt”.

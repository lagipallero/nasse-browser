# nasse-browser

A simple file browser for WebDAV servers (Synology, QNAP, Nextcloud and others), for macOS and Linux.
Built on [rclone](https://rclone.org).

## What it does

- **Browse** your server in a folder tree with sortable columns.
- **Upload, download and move** files and folders by dragging them. You can also rename and delete items and create folders.
- **Stream videos** to VLC or another player without downloading them first. The Transfers window shows each stream, and
  can end or reset it.
- **Preview** files with the space bar, as in Finder.
- **Search** the opened folders as you type, or the whole server with Deep Search.
- **Resume transfers** automatically when a lost connection comes back.
- **Check copied folders:** after copying a folder, the app makes sure that every file is there with the right size.
  You can turn this off in **Settings → Compare & Verify**.
- **Verify transfers:** compare each copied file's MD5 checksum with the original (needs a Synology NAS).
  Turn it on in **Settings → Compare & Verify**.
- **Compare & verify** a file or folder on the server with one on your computer: names, sizes, dates and contents. Comparing
  contents needs a Synology NAS, and can be slow with large files. You can then copy single files either way, update a
  whole side, or sync both.
- **Merge folders:** when you copy a folder to a place that already has it, on the server or on your computer, you can add only
  the missing files (**Merge**), or also overwrite the ones that are there (**Replace**). Nothing is deleted.
- **Names with ä, ö, é…:** these can be stored in two ways that look the same, and most servers take them for different
  names. Files are always copied into the folder that's there already, however its name is stored, and new names on the
  server are written the standard way.
- **Symbolic links** on your computer are skipped. **Follow symbolic links** (Settings → Transfers, experimental) follows one
  that you upload or compare yourself, or merge a download into. Links inside folders are always skipped.
- **Folder sizes:** right-click a folder to see its total size. The app keeps it on your computer and updates it after your
  transfers.
- **Read-only mode** protects the files on the server: you can only add new ones, after confirming.
- **Share public links** to files and folders with Synology Drive (needs a Synology NAS).
- **OpenVPN:** connect a VPN automatically before the server, if you need one.

Passwords are stored in the macOS Keychain or your Linux desktop's keyring, if it has one.

## Install

Download the latest version from the [Releases page](https://github.com/lagipallero/nasse-browser/releases/latest).

### macOS

Requires macOS 14 or later, on Apple Silicon or Intel.

1. Unzip `nasse-browser-<version>-macos-universal.zip` and move **nasse-browser** to your Applications folder.
2. Open it. The first time, macOS says it can't verify the developer. Go to **System Settings → Privacy & Security**
   and click **Open Anyway**.

Later versions install themselves: choose **nasse-browser → Check for Updates…**. (Versions up to 1.4 don't have this yet:
replace the app by hand once.)

**To use a VPN**, the app also needs its VPN helper, which requires OpenVPN from [Homebrew](https://brew.sh). (Without a VPN,
you can skip this.)

1. Install Homebrew if you don't have it, and then OpenVPN: `brew install openvpn`
2. In nasse-browser, go to **Settings → VPN** and click **Set Up VPN Helper…**. macOS asks for an administrator's password once.

### Linux

Requires Python 3.9 or later. In the folder you downloaded the file to, run:

```sh
tar xzf nasse-browser-*-linux.tar.gz
cd nasse-browser-linux
./install.sh
```

This installs the app for your user only, without root, and adds it to your applications menu. Anything else it needs
is downloaded automatically. Later versions install themselves: choose **Help → Check for Updates…**. (Versions up to 1.7 don't
have this yet on Linux: install the new version by hand once.) If something doesn't work, see the [Linux guide](linux/README.md).

## Get started

Open **Settings**, enter your server's address, username and password, and click **Save**. (The first time you open the app,
it asks whether to import settings from a file instead.)

To share a file or folder from a Synology NAS, right-click it and choose **Share…**. The NAS needs the Synology Drive
Server package, and the shared folder must be a team folder in the Synology Drive Admin Console. A link symbol marks what
is shared; click it to copy the public link. (To hide the symbols, turn off **View → Show Link Symbols on Shared Items**.)
Links use your VPN server's address; if your NAS has another public address, or you don't use a VPN, enter it in
**Settings → Sharing**. You can also turn Synology Drive off there.

You can hide folders you don't need: right-click one and choose **Hide Folder**. To see hidden items again, choose
**View → Show Hidden Items** (⇧⌘., or Ctrl+Shift+. on Linux). Nothing changes on the server.

**Export Settings…** (in the **nasse-browser** menu on macOS, **Edit** on Linux) saves the settings you choose in one file, for a
backup or another computer. The Mac and Linux versions read each other's files.
**Import Settings…** reads it. Your VPN settings with the `.ovpn` file, and your usernames and passwords, are only included if
you tick them. The `.ovpn` file, usernames and passwords are encrypted with a password you choose.

To use a VPN, choose your `.ovpn` file in **Settings → VPN**, click **Set Up VPN Helper…** once, and turn on
**Connect to a VPN before connecting to the server**. On macOS, the helper needs OpenVPN from Homebrew: see
[Install](#macos).

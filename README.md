# Dotbucket

A file browser for S3, SFTP, FTP and WebDAV on the Mac. Add a connection, open a bucket or a folder, and work with what is there as you would in the Finder: look at files, edit text and code where it lies, send files up and bring them down. Free and open source, for macOS 14 or later on Apple silicon.

![A folder of a bucket, with one file's details](docs/browse.png)

## Connections

- **S3**: an access key, a secret key and a region, and if you like a bucket and a folder in it. Amazon S3 and anything else that speaks S3: Cloudflare R2, Backblaze B2, Wasabi, DigitalOcean Spaces, MinIO, or a server of your own.
- **SFTP**: a server and a user name. It signs in through this Mac's own ssh, so your keys, your agent and `~/.ssh/config` work as they do in Terminal. A password works too.
- **FTP** and **FTP with TLS**: a server, a user name and a password.
- **WebDAV**: an address, a user name and a password.

**Bucket** and **Folder** (on S3) and **Open at** (on a file server) make a connection open straight there. On S3 it then never asks for the list of buckets, so keys that may only see one bucket or one folder work. With such keys and no bucket filled in, **Open Bucket…** (⇧⌘O) opens one by its name, and Dotbucket remembers it.

**Disconnect** (⌘E, or the eject button beside the open connection) closes a connection and keeps it in the list. Nothing is opened by itself: Dotbucket starts on no connection and waits for you to pick one.

Secret keys and passwords are kept in the macOS Keychain and nowhere else.

![The form for a new connection](docs/connection.png)

## Getting around

- **Go To** (⌘L) opens a folder by its path without listing the ones above it: `s3://bucket/folder/`, `/var/www/site`, an address, or just `folder/file`.
- Click the steps of the path. ⌘F filters the folder on show. Click a column to sort by it.
- Pin a folder (⇧⌘P) to keep it in the sidebar.
- A long folder shows its first thousand items. Scroll to the end for the next thousand, or press **Load More** or **Load All**; **Stop** (⌘.) ends a long listing.

## Looking and editing

Open a file (double click, or ⌘↓) and it shows inside the window:

- **Text and code** open in an editor with line numbers and colours for some thirty languages. ⌘S saves back to where the file lies; ⌘F finds. If the file changed on the server while you had it open, Dotbucket asks before replacing it.
- **Pictures, PDFs, sound and film** show as they are.
- ← and → step through the folder. Space still gives a Quick Look.

![A script open in the editor](docs/editor.png)

## Files

- **Upload**: drop files or folders on the list or on a folder in it. Large files go up in parts.
- **Download**: files or whole folders. Drag rows to the Finder, or press ⇧⌘D.
- New Folder, Rename, Move to…, Copy and Paste, Delete. Deleting always asks first and says how much a folder holds.
- **Share Link** (S3) makes a link that works without keys for an hour, a day or a week.
- **Details** (⌘I) shows size and dates, and what the server knows besides: storage class, type and labels on S3, permissions and owner on a file server.

Every transfer shows how far it is, in percent, files and bytes, with the speed and the time left. The Dock icon shows the whole. Transfers can be paused, resumed and stopped, and a download never overwrites a file that is already there.

![Transfers under the list](docs/transfers.png)

![A web host over FTP](docs/server.png)

## Install

Download the disk image from [dotbucket.app](https://dotbucket.app) or from the [latest release](https://github.com/ysrdevs/dotbucket/releases/latest), open it and drag Dotbucket to Applications. It is signed and notarized by Apple.

## Updates

Once a day Dotbucket asks GitHub whether a newer version is out. When one is, a card says what is new; **Install** downloads it, checks that it is Dotbucket, signed by its developer and notarized by Apple, puts it in place and restarts. With a transfer going or text unsaved, the new version waits for a restart or the next quit. **Check for Updates…** is in the Dotbucket menu, and the daily look can be switched off in Settings.

![The card that offers a new version](docs/update.png)

## Build

```
Scripts/build.sh release
open build/Dotbucket.app
```

It is a Swift package with no dependencies. The Xcode app is not needed, only the command line tools.

## Checks

The app checks itself against small servers of its own, with nothing on screen and nothing of yours touched:

```
DOTBUCKET_HOME=$(mktemp -d) build/Dotbucket.app/Contents/MacOS/Dotbucket --self-test browser
```

The checks are `sign`, `s3`, `transfers`, `browser`, `connections`, `sftp`, `webdav`, `ftp`, `viewer`, `update` and `keychain`. How the app works is in [docs/NOTES.md](docs/NOTES.md).

MIT licence.

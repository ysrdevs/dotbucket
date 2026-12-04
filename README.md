# Dotbucket

A file browser for S3, SFTP, FTP and WebDAV on the Mac. Add a connection, open a bucket or a folder, and work with what is there as you would in the Finder: look at files, edit text and code where it lies, send files up and bring them down. Free and open source, for macOS 14 or later on Apple silicon.

![A folder of a bucket, with one file's details](docs/browse.png)

## Connections

- **S3**: an access key, a secret key and a region. Amazon S3 and anything else that speaks S3: Cloudflare R2, Backblaze B2, Wasabi, DigitalOcean Spaces, MinIO, or a server of your own.
- **SFTP**: a server and a user name. It signs in through this Mac's own ssh, so your keys, your agent and `~/.ssh/config` work as they do in Terminal. A password works too.
- **FTP** and **FTP with TLS**: a server, a user name and a password.
- **WebDAV**: an address, a user name and a password.

**Open at** takes a bucket or a folder, such as `photos/2026/trips` or `/var/www`. The connection then opens straight there. On S3 it never asks for the list of buckets, so keys that may only see one folder work.

Secret keys and passwords are kept in the macOS Keychain and nowhere else.

![The form for a new connection](docs/connection.png)

## Getting around

- **Go To** (⌘L) opens a folder by its path without listing the ones above it: `s3://bucket/folder/`, `/var/www/site`, an address, or just `folder/file`.
- Click the steps of the path. ⌘F filters the folder on show. Click a column to sort by it.
- Pin a folder (⇧⌘P) to keep it in the sidebar.
- A very large folder is listed a thousand at a time while you already look at the first ones.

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

The checks are `sign`, `s3`, `transfers`, `browser`, `connections`, `sftp`, `webdav`, `ftp`, `viewer` and `keychain`. How the app works, and what has not been tried against a real server yet, is in [docs/NOTES.md](docs/NOTES.md).

MIT licence.

# Dotbucket

An S3 browser for the Mac. Add your keys, open a bucket or one folder of it, and work with what is there as you would in the Finder. Free and open source, for macOS 14 or later on Apple silicon.

![A folder of a bucket, with one file's details](docs/browse.png)

## Connections

A connection is an access key, a secret key and a region. It works with Amazon S3 and with anything else that speaks S3: Cloudflare R2, Backblaze B2, Wasabi, DigitalOcean Spaces, MinIO, or a server of your own.

**Open at** takes a bucket or a folder, such as `photos/2026/trips`. The connection then opens straight there and never asks for the list of buckets, so keys that may only see one folder work.

The secret key is kept in the macOS Keychain and nowhere else.

![The form for a new connection](docs/connection.png)

## Getting around

- Click the steps of the path, or press ⌘L and type or paste a path: `s3://bucket/folder/`, an Amazon address, or just `folder/file`.
- ⌘F filters the folder on show. Click a column to sort by it.
- Pin a folder (⇧⌘P) to keep it in the sidebar.
- A very large folder is listed a thousand at a time while you already look at the first ones.

## Files

- **Upload**: drop files or folders on the list or on a folder in it. Large files go up in parts.
- **Download**: drag rows to the Finder, or press ⇧⌘D.
- **Preview**: Space shows a picture, text or PDF without keeping it.
- New Folder, Rename, Move to…, Copy and Paste, Delete. Deleting always asks first and says how much a folder holds.
- **Share Link** makes a link that works without keys for an hour, a day or a week.
- **Details** (⌘I) shows size, dates, storage class, type and the object's own labels.

Transfers show their progress, and can be paused, resumed and stopped. A download never overwrites a file that is already there.

![Transfers under the list](docs/transfers.png)

## Build

```
Scripts/build.sh release
open build/Dotbucket.app
```

It is a Swift package with no dependencies. The Xcode app is not needed, only the command line tools.

## Checks

The app checks itself against a small S3 server of its own, with nothing on screen and nothing of yours touched:

```
DOTBUCKET_HOME=$(mktemp -d) build/Dotbucket.app/Contents/MacOS/Dotbucket --self-test browser
```

The checks are `sign`, `s3`, `transfers`, `browser`, `connections` and `keychain`. How the app works, and what has not been tried against a real account yet, is in [docs/NOTES.md](docs/NOTES.md).

MIT licence.

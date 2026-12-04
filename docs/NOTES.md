# How Dotbucket works

Notes for whoever works on the code. The README says what the app does; this says how and why.

## Layout

```
Sources/Dotbucket
  App/       startup, the menu bar, the switches for checks and pictures
  Kit/       the look: colours, the dot font, pictures made of dots, buttons and fields
  S3/        request signing, addresses, the client, whole-folder operations
  Store/     what every kind of store has in common, and the file servers: SFTP, FTP, WebDAV
  Model/     connections and their secrets, settings, transfers
  Browser/   the window: its model, sidebar, path bar, file list, status line
  Viewer/    files shown inside the window: the editor and its colours, pictures, PDFs, sound and film
  Update/    new versions: asking GitHub, the card, checking and installing
  Panels/    cards shown over the window, the details pane, the transfers panel
  Check/     the fake servers, the self-tests, made-up data for pictures
Scripts/     build, icon, pictures for docs/, the disk image
```

It is a Swift package with one program and no dependencies. `Scripts/build.sh` wraps the program in an app bundle
and signs it with an Apple Development identity when there is one (so macOS sees the same app after every
rebuild and the Keychain does not ask again), ad hoc otherwise. Nothing needs the Xcode app.

Views are AppKit with layers and are laid out by hand. Nothing is drawn per frame: a progress bar is a row of
dots under a mask that the render server slides, and the dot pictures are bitmaps made once per size.

## Talking to S3

`S3Client` speaks the REST API over `URLSession` and signs every request itself (`SigV4`, Signature Version 4
with CryptoKit). Signing is checked against the worked examples in Amazon's documentation.

- **Addresses.** `Endpoint` holds the server; `target(bucket:key:)` gives the host and path for either way of
  addressing. Automatic means: host names (`bucket.s3.region.amazonaws.com`) on Amazon when the bucket's name
  can be part of a host name, and paths (`server/bucket/key`) for every other server. A connection can force
  either.
- **Regions.** A request signed for the wrong region comes back with the right one, in a header or in the
  error. The client remembers it per bucket and tries again, so the region typed only has to be roughly right
  on Amazon.
- **Clock.** If the server says this Mac's clock is too far off, the client takes the time from the server's
  `Date` header and signs with that from then on.
- **Trying again.** A dropped line, a 5xx and `SlowDown` are tried again up to four times with a growing wait.
  Bytes counted for a failed try are taken back off the progress.
- **Listing** is `ListObjectsV2` with `encoding-type=url`, a thousand keys a page. Names are compared as
  bytes, which is the order S3 itself uses.
- **Deleting** many keys uses `DeleteObjects` (a thousand a request, with `Content-MD5`); a server without it
  (501) gets single deletes.
- **Copying** is `CopyObject` up to 5 GiB and a multipart copy in 256 MiB parts above that. Rename and move
  are copy then delete, as S3 has no rename; a folder is renamed object by object, and if a copy fails nothing
  has been deleted yet.
- **Folders** are prefixes. New Folder writes an empty object whose key ends in a slash, as the S3 console
  does.
- **Share links** are presigned GET addresses, a week at most, which is S3's limit.

`S3Tree.swift` has what works on everything under a prefix: walk, measure, delete, copy, move. A folder is never
copied into itself.

## One store, four kinds

The window, the transfers and the checks talk to `Storage` (`Store/Storage.swift`) and nothing narrower. A
place is a bucket and a key. A store without buckets uses the bucket `""` and keys counted from the top of the
server, folders ending in a slash. `StoreTraits` says what a kind of store can do (buckets, share links,
storage classes, web addresses), and the window offers only that: a file server's details show permissions and
owner, and neither a class nor a Share Link.

SFTP, FTP and WebDAV are each a `FileServer`: a dozen plain calls (list a folder, look at one item, make and
remove a folder, remove a file, rename, fetch bytes from an offset, send bytes from an offset, the home folder).
Listing, walking a tree, copy, move, upload and download are built on those once, for all three.

- **Uploads** go to `<name>.dotbucket-part` beside the place they are meant for and are renamed when whole, so
  a file being replaced is never half written. A stopped upload goes on from where it was on servers that can
  add to a file.
- **Copies** are made by the server when it can (WebDAV `COPY`); otherwise the bytes pass through this Mac.
- **Deleting** a folder empties it from the bottom up, except on WebDAV, where one `DELETE` takes the lot.

**SFTP** (`SFTP.swift`) is spoken by this app; the SSH underneath is this Mac's own `/usr/bin/ssh -s sftp`, so
keys, the agent, `~/.ssh/config` and jump hosts work as in Terminal. Requests are numbered and answers come
back by number, so a listing does not wait for a transfer. A new server's key is accepted and remembered on
first contact (`accept-new`), in a `known_hosts` of the app's own beside the user's; a changed key is refused.
A password reaches ssh through `SSH_ASKPASS`: ssh starts this app a second time, that copy asks the running
app over a private socket and prints the answer (`AskPass.swift`). The password is never in a file, an
argument or the environment.

**FTP** (`FTP.swift`) is written on plain sockets. It keeps a few control connections, opens passive data
connections only (`EPSV`, then `PASV`), reads `MLSD` listings and falls back to Unix and Windows `LIST`, and
resumes with `REST` and `APPE`. With TLS it sends `AUTH TLS` right after connecting and protects the data
connections too, through Secure Transport: the only thing in macOS that can start TLS on a socket already in
use. That means TLS 1.2. Not built: FTP over TLS from the first byte (port 990), client certificates, active
mode.

**WebDAV** (`WebDAV.swift`) is `PROPFIND`, `MKCOL`, `PUT`, `GET` with ranges, `MOVE`, `COPY` and `DELETE` over
`URLSession`, with Basic or Digest sign-in. Paths are counted from the folder the connection's address names;
nothing above it is asked for.

## Connections and secrets

`Connection` is everything about a connection except its secret, and is written to `connections.json` in
Application Support. The secret key and an optional session token go to the Keychain as one generic password
per connection (service `com.ysr.dotbucket`, account the connection's id). Nothing else holds them: not the
settings, not a log, not the clipboard. The checks search the written files for the secret to make sure.

`Service` knows what each provider wants filled in. `{region}` in a server address stands for whatever the
region field holds. Two things in it follow the providers' documentation:
DigitalOcean Spaces is signed for `us-east-1` whatever the data centre, and R2 for `auto`.

`start` is a bucket or `bucket/folder`. The form shows it as two fields on S3, **Bucket** and **Folder**
(a pasted `s3://bucket/folder` in Bucket is taken apart), and as **Open at** on a file server. A connection
with it opens there and never calls `ListBuckets`; `Up` stops at that bucket. Keys that may only list one
prefix therefore work, which the checks prove against a fake server that refuses everything outside the
prefix.

Without it, a refusal to list buckets is shown with the way on: **Open Bucket…** (⇧⌘O), which takes a name
or `bucket/folder`. A bucket opened that way is kept in the connection (`buckets`) and from then on stands in
for the list the keys may not ask for; Forget Bucket in its menu drops it again.

`Probe` is what the form's Test button does: list the bucket or folder with one key, or list the buckets. A
refusal to list buckets counts as working keys, because a wrong key or signature is refused differently
(`S3Error.isDenied` is true only for AccessDenied, not for every 403); the form then says to fill in Bucket.

**Disconnect** (`disconnect`, ⌘E, the eject button on the open connection's row) cancels the listing in
flight, empties the window and, unless another window or a running transfer still uses it, shuts the client
down (for SFTP that ends the `ssh` process). The connection and its secret stay.

**Nothing is opened unasked.** A window, the one at launch included, starts on no connection and says to pick
one (`AppDelegate.newWindow`); no server hears from Dotbucket until a connection is clicked. Which connection
was used last is not kept.

## The window

`BrowserModel` has no views in it. It holds where the window is, what is listed, the order and filter, history,
and every file action, and it asks questions through `ask` (a `Prompt` with buttons). The window controller
shows those as cards. This is what lets the checks drive everything a person can do.

- A folder loads one page (a thousand items) and stops. The next page is asked for when the list is scrolled
  to within a screenful of its end, or by Load More; Load All goes on to the end and Stop (⌘.) ends it, keeping
  what has arrived and the place to go on from. Nothing is asked for by itself while a filter is typed, since
  a filter empties the list and would otherwise pull in page after page. The first version loaded up to fifty
  pages unasked, which in a folder of a million files looked like it would never end. Sorting and filtering
  25,000 rows happens off the main thread.
- Going somewhere else cancels the listing in flight; a `generation` number keeps a late answer from an old
  place out of the list.
- When an upload into the folder on show ends, the list reloads quietly and keeps its selection.
- Go to (`goTo`, the Go To button and ⌘L) takes `s3://`, an ARN, an Amazon address, an address on the
  connection's own server, a path from the top of a file server, or plain text relative to where the
  connection opens. It lists only the folder asked for, none of the ones above. Without a closing slash it
  looks once to see whether it is a folder or a file, and a file is shown selected in its folder.

Cards (`Overlay.swift`) sit inside the window instead of being sheets or separate windows: the connection form,
questions, text prompts, the share link, settings. While one is up, the menu bar's file actions are disabled.
While text is being typed, the shortcuts that mean something in text (⌘⌫, ⌘↑, ⌘↓, ⌘C, ⌘V) stay with the text.

## Looking and editing

Opening a file puts a `ViewerCard` over nearly the whole window. What it shows goes by the file's name first
and its type second (`Viewing.kind`): text, a picture, a PDF (PDFKit), sound or film (AVKit), or a plain card
with Download and Quick Look for everything else. Files come through the same fetch as Quick Look, into the
cache folder, with a bar that counts the bytes. Sound and film on S3 play from a signed link that lasts an
hour instead of being fetched first.

- **The editor** (`CodeView`) is an `NSTextView` with a ruler for line numbers. Colours are laid over the text
  as temporary attributes of the layout manager, so they are never part of an undo and never saved. They are
  put on again 0.12 s after the last key, and not at all above 600,000 characters. `Syntax` is not a parser:
  it tells comments, strings, numbers, reserved words, keys and tags apart for some thirty kinds of file.
- **Reading** (`TextFile`) tries UTF-8, UTF-16 by its mark, then Windows-1252 and Latin-1, and remembers which
  it was, whether there was a mark, and whether lines end in CR LF. Saving writes the same. Text over 4 MB is
  not opened for editing.
- **Saving** (`BrowserModel.save`) first asks the server about the file again. If its tag, or without tags
  its size and date, is no longer what was opened, nothing is written and the card asks: Replace or Cancel. On
  S3 the object is put again with its type, labels, storage class and the headers that travel with it
  (`cache-control` and the like). Its own access list, if it had one, is not carried over. On a file server
  the bytes are written over the file itself, so owner and permissions stay; that is not atomic.
- Closing the card, the window or the app with unsaved text asks first: Save, Don't Save, Cancel.

## Transfers

`TransferManager` runs up to three transfers at once (a setting). A `Transfer` is what the user sees, one file or
a folder with everything in it; under it are `FileJob`s, each remembering how far it got.

- **Uploads** over 8 MiB go as a multipart upload in 8 MiB parts, four at a time; parts grow for files that
  would need more than 10,000. Pause keeps the upload id and the parts done; resume sends only the rest.
  Stop aborts the multipart upload on the server, so nothing half-sent is left to be paid for.
- **Downloads** over 8 MiB come down in ranged chunks written straight into `<name>.dotbucket-part`, with `If-Match`
  on the ETag so a file that changes on the server mid-way is noticed. The part file is renamed when whole.
  Pause keeps the chunks done.
- A download never overwrites: a name that is taken gets a number. Keys with `..`, empty parts or control
  characters cannot leave the folder chosen.
- A file whose size changes while it is being sent fails with a plain message rather than sending a mix.
- Dragging rows to the Finder hands it file promises (`EntryPromise`); the Finder names the place and the app
  fills it through the same transfers.
- Quitting with transfers running asks first, then stops them cleanly.

Objects stored with `Content-Encoding: gzip` are unpacked by macOS on the way in, whatever the request asks
for, so their length does not match the listing. Such an object is fetched whole in one request and saved
unpacked.

A running transfer says its percent, its files and its bytes; the status line adds the speed and the time left
for everything running, and the Dock icon carries a bar for the whole, redrawn only when the percent changes.
When the last transfer ends while another app is in front, the Dock icon bounces once.

Quick Look previews are fetched into a cache folder that is emptied when the app starts and when it quits. An
object over 512 MB is not fetched just to be looked at.

## Checks

```
DOTBUCKET_HOME=$(mktemp -d) build/Dotbucket.app/Contents/MacOS/Dotbucket --self-test <name>
```

| Check | What it covers | Checks |
| --- | --- | --- |
| `sign` | Signature V4 against Amazon's examples, addresses, path parsing, dates, XML | 65 |
| `s3` | every request the client makes, both ways of addressing, regions, clock, retries, errors, scoped keys | 87 |
| `transfers` | whole files, parts, folders, pause, resume, stop, failures, where files land | 42 |
| `browser` | the window from first run on: the form, listing, paging and stopping, every file action, drops, downloads, previews, scoped keys, remembered buckets, disconnecting, windows that open nothing by themselves, menus, keys | 197 |
| `connections` | what each service fills in, what is refused, what reaches the disk | 56 |
| `sftp` | the SFTP conversation, every file action, transfers that stop and go on, signing in with a key and with a password, remembered servers | 120 |
| `webdav` | listings as servers of different makes write them, both sign-ins, every file action, transfers, a server that misbehaves | 132 |
| `ftp` | signing in, every listing style, every file action, transfers that stop and go on, several and dead connections | 150 |
| `viewer` | what kind a file is, the colours, encodings and line ends, opening, editing, saving, a file changed meanwhile, unsaved text | 98 |
| `update` | versions, GitHub's answer, release notes, the daily look, the card, the signature rule, whole installs on scratch copies | 101 |
| `keychain` | the real Keychain, with one item of its own that it removes again | 5 |

They run inside the app against servers of its own, on loopback sockets inside the same process. `FakeS3`
checks every signature independently of the client's signing code, pages listings, keeps multipart uploads,
and can be told to fail, stall, throttle, be in another region, run a wrong clock, or refuse everything
outside one prefix. `FakeDAV` and `FakeFTP` keep a tree in memory and can be told to misbehave in the ways
their kinds of server do. SFTP is checked against this Mac's own `sftp-server` program over pipes, and then
against a throwaway `sshd` on loopback with keys made for the run. Nothing is downloaded or installed, and
loopback raises no firewall or local-network question.

Every check refuses to run without `DOTBUCKET_HOME`, a scratch folder that then holds connections, settings and
made-up secrets instead of the real ones. With it set, windows are placed far off screen, the app takes no
place in the Dock, panels are never opened, and copied text goes to a pasteboard of the app's own.

| Switch | What it does |
| --- | --- |
| `DOTBUCKET_HOME=<folder>` | scratch home: nothing real is read or written, nothing is shown |
| `--self-test <name>` | run one check and exit with 0 or 1 |
| `DOTBUCKET_DEMO=<scene>` | open a window on made-up data: `browse`, `list`, `welcome`, `empty`, `transfers`, `share`, `delete`, `rename`, `settings`, `scoped`, `long`, `update`, `code`, `picture`, `markdown`, `unsaved`, `server`, `script`, `sftp`, `goto` |
| `DOTBUCKET_CAPTURE=<png>` | with a demo: write the window as a picture and exit |
| `DOTBUCKET_BACKDROP=none` | the picture without its backdrop |
| `DOTBUCKET_SCALE=2` | the scale pictures are made at |
| `DOTBUCKET_ACCENT=<name>` | `blue`, `amber`, `green`, `pink` or `white`, for one run |
| `DOTBUCKET_UPDATE_DEMO=<state>` | with the `update` demo: `available`, `long`, `downloading`, `verifying`, `ready`, `restarting`, `failed`, `byhand`, `current`, `checking`, `unreachable` |
| `DOTBUCKET_UPDATE_FEED=<url or path>` | read the newest release from there instead of GitHub; it may name a local disk image |
| `DOTBUCKET_UPDATE_AUTO=1` | with a made-up feed: press Install as well |
| `DOTBUCKET_UPDATE_TEST_IMAGE=<dmg>` | the `update` check installs from this image instead of one it makes itself |
| `--update-check` | ask GitHub which version is newest and say so in one line; installs nothing |

`Scripts/screenshots.sh` retakes every picture in `docs/` from the demo scenes. The pictures show only made-up
files; the address in the share link picture is the fake server's, and the web host in the file server
picture is the fake FTP server under a made-up name.

## Updates

`Update/` holds it all, with no library: `UpdateEngine.swift` (versions, the feed, the installer), `Updates.swift`
(the model and the daily look), `UpdateNotes.swift` (release notes set in type), `UpdateCard.swift` (the card).

- **Asking.** One request to `api.github.com/repos/ysrdevs/dotbucket/releases/latest`, with nothing about this
  Mac in it but the app's name and version. Once a day while the setting is on, the first time twenty seconds
  after launch; a look that fails is tried again within the hour and says nothing. Asked by hand (the Dotbucket
  menu, or Check Now in Settings), the answer is shown whatever it is.
- **Offering.** A newer release brings up a card with the release's text up to its Install heading. Nobody having
  asked, the card only comes up in a window that shows no other card; otherwise a line at the foot of the
  sidebar says there is one. Skip This Version keeps the daily look from bringing it up again.
- **Trust.** Nothing is trusted for where it came from. The image is mounted read-only and the app inside is
  installed only if macOS confirms one code requirement (`UpdateInstaller.requirement`): the identifier, a
  Developer ID certificate of team 9RCV543M32, and `notarized`. Its version must be newer than the one running.
  The copy that is checked is the copy that is installed. A development build fails the rule, so only an image
  from `Scripts/package.sh` can ever go in.
- **Installing.** The checked copy is made beside the app, in a folder for replacing items, and takes its place
  with `renamex_np(RENAME_SWAP)`. Then `/bin/sh` waits for this process to end and runs `open -n` with the same
  arguments and every `DOTBUCKET_` variable, which is what keeps a relaunched test copy a test copy.
- **Not in the middle of things.** With a transfer going or text unsaved when the copy is ready, it waits
  (`.ready`): Restart Now asks the questions a quit would ask, and a plain quit puts the copy in place on the
  way out, so the next start is the new version.
- **Where it cannot replace itself** (a folder it may not change, a read-only disk, a copy macOS runs from a
  temporary place), the checked image is kept and offered to be opened.

The `update` check makes a disk image of the running copy in the scratch folder and installs it over scratch
copies, under a stand-in rule that asks only for the identifier, since Apple has never seen that image; under the
real rule it has to be refused, and is. Given a notarized image, the same steps run under the real rule.

## The disk image

`Scripts/package.sh` builds `dist/Dotbucket-<version>.dmg`: an Apple silicon build signed with Developer ID and
the hardened runtime, notarized, stapled, and put in an install image whose window is drawn by
`Scripts/make-dmg-background.swift` and laid out by `Scripts/make-dmg-layout.swift`. The image is signed and
notarized too. The app needs no entitlements: it loads only system libraries, and starting the Mac's own `ssh`
is allowed as it is. The name of the notary profile on the Mac that packages goes in `Scripts/local.env`, which
is not in the repository. Raise `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist`
before packaging a new version.

The build in `build/` is signed with a development identity and the packaged one with Developer ID. The Keychain
ties a saved secret to the app that saved it, so going from one to the other makes macOS ask once for each
connection.

## Not built

Making and deleting buckets, versions, access lists and policies, changing an object's storage class or labels,
restoring from Glacier, reading keys from `~/.aws/credentials`, syncing a folder, changing permissions on a file
server, FTP over TLS from the first byte.

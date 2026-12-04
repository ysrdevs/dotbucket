# How Dotbucket works

Notes for whoever works on the code. The README says what the app does; this says how and why, and what is
still unproven.

## Layout

```
Sources/Dotbucket
  App/       startup, the menu bar, the switches for checks and pictures
  Kit/       the look: colours, the dot font, pictures made of dots, buttons and fields
  S3/        request signing, addresses, the client, whole-folder operations
  Model/     connections and their secrets, settings, transfers
  Browser/   the window: its model, sidebar, path bar, file list, status line
  Panels/    cards shown over the window, the details pane, the transfers panel
  Check/     the fake S3 server, the self-tests, made-up data for pictures
Scripts/     build, icon, pictures for docs/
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

## Connections and secrets

`Connection` is everything about a connection except its secret, and is written to `connections.json` in
Application Support. The secret key and an optional session token go to the Keychain as one generic password
per connection (service `com.ysr.dotbucket`, account the connection's id). Nothing else holds them: not the
settings, not a log, not the clipboard. The checks search the written files for the secret to make sure.

`Service` knows what each provider wants filled in. `{region}` in a server address stands for whatever the
region field holds. Two things in it are from the providers' documentation and not from trying them:
DigitalOcean Spaces is signed for `us-east-1` whatever the data centre, and R2 for `auto`.

**Open at** (`start`) is a bucket or `bucket/folder`. A connection with it opens there and never calls
`ListBuckets`; `Up` stops at that bucket. Keys that may only list one prefix therefore work, which the checks
prove against a fake server that refuses everything outside the prefix. Without it, a refusal to list buckets
is shown with the way on: type a path.

`Probe` is what the form's Test button does: list the Open at folder with one key, or list the buckets. A
refusal to list buckets counts as working keys, because a wrong key or signature is refused differently
(`S3Error.isDenied` is true only for AccessDenied, not for every 403).

## The window

`BrowserModel` has no views in it. It holds where the window is, what is listed, the order and filter, history,
and every file action, and it asks questions through `ask` (a `Prompt` with buttons). The window controller
shows those as cards. This is what lets the checks drive everything a person can do.

- A folder loads page after page by itself, up to fifty pages (50,000 items); past that it stops and offers
  Load More. The first page is on show while the rest arrive. Sorting and filtering 25,000 rows happens off
  the main thread.
- Going somewhere else cancels the listing in flight; a `generation` number keeps a late answer from an old
  place out of the list.
- When an upload into the folder on show ends, the list reloads quietly and keeps its selection.
- Go to (`goTo`) takes `s3://`, an ARN, an Amazon address, an address on the connection's own server, or plain
  text relative to the connection's bucket. Without a closing slash it looks once to see whether it is a
  folder or a file, and a file is shown selected in its folder.

Cards (`Overlay.swift`) sit inside the window instead of being sheets or separate windows: the connection form,
questions, text prompts, the share link, settings. While one is up, the menu bar's file actions are disabled.
While text is being typed, the shortcuts that mean something in text (⌘⌫, ⌘↑, ⌘↓, ⌘C, ⌘V) stay with the text.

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
| `browser` | the window from first run on: the form, listing, paging, every file action, drops, downloads, previews, scoped keys, menus, keys | 169 |
| `connections` | what each service fills in, what is refused, what reaches the disk | 37 |
| `keychain` | the real Keychain, with one item of its own that it removes again | 5 |

They run inside the app against `FakeS3`, an S3 server on a loopback socket inside the same process. It
checks every signature independently of the client's signing code, pages listings, keeps multipart uploads,
and can be told to fail, stall, throttle, be in another region, run a wrong clock, or refuse everything
outside one prefix. Nothing is downloaded or installed for it, and loopback raises no firewall or local-network
question.

Every check refuses to run without `DOTBUCKET_HOME`, a scratch folder that then holds connections, settings and
made-up secrets instead of the real ones. With it set, windows are placed far off screen, the app takes no
place in the Dock, panels are never opened, and copied text goes to a pasteboard of the app's own.

| Switch | What it does |
| --- | --- |
| `DOTBUCKET_HOME=<folder>` | scratch home: nothing real is read or written, nothing is shown |
| `--self-test <name>` | run one check and exit with 0 or 1 |
| `DOTBUCKET_DEMO=<scene>` | open a window on made-up data: `browse`, `list`, `welcome`, `empty`, `transfers`, `share`, `delete`, `rename`, `settings`, `scoped` |
| `DOTBUCKET_CAPTURE=<png>` | with a demo: write the window as a picture and exit |
| `DOTBUCKET_BACKDROP=none` | the picture without its backdrop |
| `DOTBUCKET_SCALE=2` | the scale pictures are made at |
| `DOTBUCKET_ACCENT=<name>` | `blue`, `amber`, `green`, `pink` or `white`, for one run |

`Scripts/screenshots.sh` retakes every picture in `docs/` from the demo scenes. The pictures show only made-up
files; the address in the share link picture is the fake server's.

## Not tried for real

Everything above is proven against the fake server only. None of this has been tried yet:

- **Any real account.** Not Amazon S3, R2, B2, Wasabi, Spaces or MinIO. The signing matches Amazon's published
  examples, and the fake server checks signatures on its own, but a real service may differ in small things:
  an error code, a header, how it reports a region.
- The **Spaces** signing region and the provider address patterns come from documentation.
- **By hand.** Nobody has clicked through the app. Real drags to and from the Finder, the Quick Look panel,
  the open and save panels, scrolling a long list, resizing, and VoiceOver are checked only as far as code
  can stand in for a hand.
- **The Keychain on another build.** The check adds and reads its own item in one run. A copy signed ad hoc on
  a Mac without a signing identity may be asked for the Keychain password after each rebuild.
- **A server on the local network.** macOS will ask once whether Dotbucket may find devices on the network.
- **Self-signed certificates** are not accepted; a server with one needs plain `http://` or a real
  certificate.
- **Very large things.** Files over a few hundred megabytes, multipart copies over 5 GiB (checked with the
  limit turned down), and folders past 25,000 items.
- **Session tokens** are signed in headers and checked; share links made with one have not been checked.

## Not built

Making and deleting buckets, versions, access lists and policies, changing an object's storage class or labels,
restoring from Glacier, reading keys from `~/.aws/credentials`, syncing a folder, updates from within the app, a
packaged and notarized download, a website.

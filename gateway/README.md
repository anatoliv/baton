# baton-gateway

The Baton apps call this your **Baton server**, to tell it apart from your **music server**
(Navidrome or another Subsonic server, which holds your library). Both can run on the same
machine. [The two servers Baton uses](../HELP.md#the-two-servers-baton-uses) explains the
difference in plain words; this page is the technical setup.

A small service that does two jobs for Baton, and you can use either one without the other:

- **Shared settings.** Keeps the preferences that belong to *you* rather than to a device —
  the equalizer, crossfade, radio bans, podcast subscriptions, search history and the music
  friend's provider and model — in step between your Mac and your iPhone. Secrets are never
  among them: they live in each device's Keychain and travel by pairing instead. Navidrome has no
  client-preference API and never will, so these need somewhere else to live, and the
  gateway is the one place both devices already sign in to.
- **The music friend's brain, at home.** The phone posts a message; the gateway runs the
  same agent loop the Mac app ships, with the tools bound straight to Navidrome. Your model
  provider key stays on the server instead of on the phone.

It builds and runs on macOS and on Linux. The natural home for it is whatever box already
runs Navidrome.

## Running it

Requires Swift 6. From a checkout of this repository:

```sh
export BATON_GATEWAY_TOKEN="a-long-random-string-you-make-up"
export NAVIDROME_URL="https://music.example.com"
export NAVIDROME_USER="you"
export NAVIDROME_PASSWORD="…"

cd gateway
swift run -c release baton-gateway
```

It prints the port it is listening on and the server it is pointed at, then stays in the
foreground. Those four variables are required and it exits rather than starting without
them — a gateway that came up with no token would be an open door, and one with no library
has nothing to answer about.

Check it from another machine:

```sh
curl -s http://gateway.example:8788/health
# {"status":"ok", "navidrome":{"reachable":true,"probe":"answered","probe_ms":84, …}, …}
# {"status":"navidrome-unreachable", "navidrome":{"probe":"timedOut","probe_ms":2005, …}, …}
```

`/health` is the only route that doesn't need the token, which is what makes it usable as an
uptime check. It answers in **at most about two seconds**: the Navidrome ping behind it is held
to a wall clock, so an unreachable library is reported promptly instead of after the transport's
own two minutes of patience. Read `navidrome.summary` before acting on the headline —
`navidrome-unreachable` covers both "nothing answered in 2s" and "the server rejected the ping",
and the second of those can be a wrong password rather than a server that is down.

## Configuration

Everything is an environment variable.

| Variable | Default | What it does |
|---|---|---|
| `BATON_GATEWAY_TOKEN` | **required** | The bearer token both devices present. Invent a long random one. |
| `NAVIDROME_URL` | **required** | Your music server. |
| `NAVIDROME_USER` | **required** | The user the gateway curates as. |
| `NAVIDROME_PASSWORD` | **required** | That user's password. Sent to Navidrome token-salted, never in the clear. |
| `BATON_GATEWAY_PORT` | `8788` | Listen port. |
| `BATON_STATE_FILE` | `$XDG_DATA_HOME/baton/baton-state.json` | Where shared settings are kept. |
| `BATON_LLM_PROVIDER` | `anthropic` | `anthropic` or `openai-compatible`. |
| `BATON_LLM_MODEL` | `claude-haiku-4-5-20251001` | Model id. |
| `BATON_LLM_BASE_URL` | the provider's own | Point this at a LiteLLM or Ollama box on your LAN. |
| `BATON_LLM_API_KEY` | empty | Key for the provider. |
| `BATON_LLM_LOCAL` | unset | `1` when that model is on your network under a name the address rule cannot read (a Docker service, a bare host name). Book tasks (`/v1/books/complete`) use the model only when it is local. |
| `BATON_TTS_KOKORO_URL` | `http://127.0.0.1:8880` | Kokoro, for rendering books. Any host on your LAN. |
| `BATON_TTS_CHATTERBOX_URL` | unset | Chatterbox, only if a book's voices use it. |
| `BATON_RENDER_CONCURRENCY` | `2` | TTS requests in flight per book. |
| `BATON_BOOKS_MAX_BYTES` | 4 GiB | Space for rendered books, separate from parked files. |
| `BATON_BOOKS_KEEP_FINISHED_DAYS` | `30` | How long a finished book's audio stays. |
| `BATON_FFMPEG` | `ffmpeg` on `PATH` | The encoder for chapters. Without it, books are off and say so. |
| `BATON_IMPORT_DIRECTORY` | unset (off) | The folder added tracks are written to, inside Navidrome's music folder, for example `/music/Baton Uploads`. Absolute path. Unset or empty turns adding music off. See [Adding music](#adding-music). |
| `BATON_IMPORT_MAX_BYTES` | 100 MB | The largest track accepted, in bytes. At most 200 MB. |
| `BATON_APNS_KEY_FILE` | unset | The APNs auth key (`.p8`) for the book-ready push, in a file only its owner can read (`chmod 600`); a file others can read is refused. With the next two, turns the push on. |
| `BATON_APNS_KEY_ID` | unset | That key's ten-character ID. |
| `BATON_APNS_TEAM_ID` | unset | The developer team's ten-character ID. |
| `BATON_APNS_TOPIC` | `io.tonebox.baton` | The app the push is for. |
| `BATON_APNS_ENVIRONMENT` | `production` | `production` (TestFlight, App Store) or `sandbox` (development builds). A token from the other environment is refused with `503`. |

The `BATON_LLM_*` variables are for the music friend, and for the phone's book recaps when
the model is on your network. Leave them unset and the gateway still starts and still syncs
settings; only `/v1/agent` and `/v1/books/complete` will fail.

`BATON_STATE_FILE` defaults under the XDG data directory rather than the working directory
on purpose. Run by hand from a checkout, the working directory is fine — but under systemd
or Docker it is `/`, so the file would land somewhere surprising or unwritable and your
settings would quietly vanish on every restart. Under a container, set it explicitly and put
it on a mounted volume.

`deploy/compose.yml` does exactly that: `BATON_STATE_FILE=/var/lib/baton-gateway/baton-state.json`,
which is the named volume, and the parked files sit beside it because `filesDirectory` is derived
from that path. **This was missing until 2026-09-09 and the compose comment claimed otherwise**
the state file was landing in the container's writable layer, so
`docker compose up --force-recreate` — which is how `deploy.sh` starts the gateway, and the only
way a rotated token takes effect — destroyed the shared settings and every file in flight on every
deploy. Nobody noticed because both devices simply re-seed the document afterwards. `deploy.sh`
now moves the old file onto the volume before recreating anything, and checks its digest across
the restart rather than assuming.

## Where your settings live

One JSON file, at `BATON_STATE_FILE`. It is a plain document you can open and read, and it
holds settings only — no listening history, no credentials, no library data.

Each setting carries when it changed and which device changed it, so a conflict is resolved
one setting at a time rather than one device at a time. Two devices changing different things
never overwrite each other. Lists — search history, filter history, podcast subscriptions —
are merged rather than replaced, because "newest wins" would delete whatever the quieter
device had.

Writes are atomic and the body is validated as JSON before it lands, so a truncated PUT
cannot leave a file that every later read chokes on. Back it up like any other small config
file; losing it costs you your preferences, nothing more.

## Security

**There is no TLS here.** The gateway speaks plain HTTP, because on a home network behind a
reverse proxy that is the simpler and more honest arrangement. Every route except `/health`
requires the bearer token, compared in constant time.

If the gateway is only ever reached over your own LAN or a VPN such as Tailscale or
WireGuard, plain HTTP is fine. **If it is reachable from the internet, put it behind a
reverse proxy that terminates TLS** — Caddy, nginx, or Cloudflare Tunnel. The token is sent
in a header on every request, and a bearer token over plain HTTP across the open internet is
a password shouted across a room.

Treat the token like a password: anyone holding it can read and rewrite your settings and
spend your model provider key. Change it by restarting with a new value and updating both
devices.

## Routes

| Route | Auth | What it's for |
|---|---|---|
| `GET /health` | none | Liveness, and whether Navidrome answers. |
| `GET /v1/state` | token | Read the shared settings document. |
| `PUT /v1/state` | token | Replace it. Body must be JSON. `409` if the document has moved on. |
| `POST /v1/agent` | token | One conversation turn. Body: `{"message": "...", "player_context": "..."}`. |
| `GET /v1/device/poll` | token | A player parks here waiting for a command. `204` when there's nothing. |
| `POST /v1/device/result` | token | A player reports back what happened. |
| `PUT /v1/books/{id}` | token | Submit a prepared book to render. Streamed like a file upload. |
| `PUT /v1/books/{id}/upload` | token | A book another device made itself (the Mac, with its own voices): its prepared book, kept as a job the gateway never renders, every chapter `queued` until its audio arrives. The same book again answers with the job already there. Needs no ffmpeg. |
| `PUT /v1/books/{id}/chapters/{n}/timing` | token | That uploaded book's chapter *n* read-along timing (JSON, at most 2 MB), sent before its audio. |
| `PUT /v1/books/{id}/chapters/{n}` | token | That uploaded book's chapter *n* M4A, with `X-Baton-SHA256` (checked against the bytes received; `422` and nothing kept on a mismatch) and `X-Baton-Duration`. Bounded by the upload size limit and the books' space (`507` when full). The last chapter makes the book `ready`. `409` for a book the gateway renders itself. |
| `GET /v1/books` | token | Every book, its chapters' state, and the space used and allowed. |
| `GET /v1/books/{id}` | token | One book: per chapter `queued`, `rendering`, `encoding`, `ready` or `failed`. Each summary, here and in the listing, names its `documentID`, so a device that did not send the book can adopt it. |
| `GET /v1/books/{id}/book` | token | The prepared book the job was made from (JSON), for a device that did not send it: the chapter words for read-along, and what Render Again starts from. |
| `GET /v1/books/{id}/chapters/{n}` | token | Chapter *n*'s M4A, with `X-Baton-SHA256` and `X-Baton-Duration`. |
| `GET /v1/books/{id}/chapters/{n}/timing` | token | Chapter *n*'s read-along timing: each chunk's text with its start and end in seconds (JSON). 404 for a chapter made before timing was kept, which a client reads as "no highlight", as it does from a gateway without this route. |
| `GET /v1/books/{id}/export.m4b` | token | The whole book as one audiobook with chapter marks (ffmpeg stream copy, made on request and not kept); 409 until every chapter is ready. |
| `POST /v1/books/{id}/finished` | token | The listener reached the end; retention starts counting, and the book's `removesAt` says when it goes. |
| `DELETE /v1/books/{id}` | token | Stop rendering and remove it. |
| `POST /v1/books/complete` | token | One book task, such as a recap, by the gateway's own model (`{"system","user","max_tokens"}` → `{"text","model"}`), for a phone that reaches a model only through here. Only when that model is on your network: loopback, `.local`, a private or Tailscale address, or `BATON_LLM_LOCAL=1`; a cloud model is refused with `403` and the reason. At most 32,000 characters in, 2,048 tokens out and 120 seconds. |
| `POST /v1/speech/preview` | token | A few seconds of a voice (`{"text","voice","speed"}`), for choosing one. |
| `PUT /v1/push/devices/{uuid}` | token | This install's APNs token for the book-ready push (`{"token":"<hex>","environment":"production"}`); replaces an earlier one. `503` and nothing kept when push is off or the token is for the other environment. |
| `DELETE /v1/push/devices/{uuid}` | token | Forget the install and the books it waits on. |
| `GET /v1/library/import` | token | Whether adding music is set up: `{"enabled","writable","folder","maxBytes","musicServer","formats"}`, or `{"enabled":false,"reason"}`. `musicServer` is `NAVIDROME_URL`'s origin; the apps offer "My library" only when it is the server they play from. See [Adding music](#adding-music). |
| `GET /v1/library/import/{sha256}` | token | Whether these bytes were added before and are still there: `{"path","sha256"}`, or 404. |
| `PUT /v1/library/import` | token | One track, streamed like a file upload, with `X-Baton-SHA256`, `X-Baton-Format` and the tags as percent-encoded `X-Baton-Title`/`-Artist`/`-Album` (and `X-Baton-Track`). Streamed only for a token holder while importing is on. Saved as `<folder>/<Artist>/<Album>/<NN Title>.<ext>`, never over an existing file, then Navidrome is asked to scan with this server's own `NAVIDROME_USER`. `201` added, `200` duplicate, `401`, `404` off, `413`, `415`, `422`, `500` not writable. |
| `GET /v1/voices` | token | The voices the voice server offers, for the phone's narrator choice: `{"voices":[{"spec":"kokoro:af_heart","engine":"kokoro","id":"af_heart","language":"en"}],"sources":{"kokoro":"server"}}`. From each engine's `/v1/audio/voices`, kept 60 s; Kokoro's English voices stand in (`"built-in"`) when Kokoro does not answer. |

### The shared settings document has a revision

Both `/v1/state` answers carry two headers:

- `X-Baton-State-Revision` is which write of the document this is. It goes up by one on every
  successful PUT. A client sends the revision it read back on its own PUT; if the document has
  moved on since, the write is refused with `409 Conflict` and the client reads and merges
  again. Without this, two devices that synced at the same time would each replace the other's
  write and both would report success, because the PUT is a whole-file replace.
- `X-Baton-Server-Time` is the gateway's clock, in seconds since 1970. Every timestamp inside
  the document is expressed in it, so two devices whose own clocks disagree still order their
  edits the same way. A device an hour ahead used to win every conflict for a setting until the
  other one edited past that future time.

A PUT that sends no revision is still accepted, so a device running an older build keeps
syncing. It just cannot be told that it lost a race.

The last two are how "play something mellow" reaches your speakers: the curation tools run
on the gateway against Navidrome, and the playback verbs dispatch to whichever device is
holding the long poll. With nothing listening, those tools say so rather than pretending.

## Books

The gateway renders **document clippings** (`specs/document-clippings.md`): a Mac or a phone
imports a PDF or a text file, shapes it into a *prepared book* (chapters cut into sentence-sized
chunks, with voices and pauses), and submits it here. The gateway asks the TTS host for each
chunk, joins them, encodes each chapter to M4A with ffmpeg, and keeps them for both devices to
collect. Once submitted, nothing depends on the device that sent it: a Mac can sleep and a
phone can be locked.

- **Chapter 1 first**, so listening starts while the rest renders.
- **A TTS host that stops answering pauses the book** (its status says why) and is retried
  with backoff. The book is never finished in another voice.
- **Restarts resume.** Jobs and a content-addressed chunk cache live under `books/` beside the
  state file, so a redeploy carries on where it stopped and a re-render of the same text in the
  same voice costs no TTS at all.
- **Space is separate from parked files** and governed differently. Parked files are evicted
  oldest first, which would take chapter 1 of the book someone is halfway through. A finished
  book's audio goes `BATON_BOOKS_KEEP_FINISHED_DAYS` after it was finished, or earlier, oldest
  finished first, when space runs out. **An unfinished book is never evicted**, and a new one
  that does not fit is refused with `507` and a reason.

- **The phone that sent a book is told when chapter 1 is stored** (`specs/book-ready-push.md`),
  by an APNs alert with fixed words ("Chapter 1 is ready") and no title, path or book id: the
  phone names itself in `X-Baton-Notify-Device` on its first send, and `PUT /v1/push/devices`
  gave its token. Off without the `BATON_APNS_*` settings; the phone then learns when Baton opens
  or iOS grants its background refresh, as before.

Synthesis and encoding need not be on the same machine: point `BATON_TTS_KOKORO_URL` at the GPU
box's Kokoro and run the gateway wherever it already runs.

## Adding music

Navidrome has no upload command: it only knows the files in the folder it scans. So when someone
picks **Add to my library** in Baton, the app sends the file here and this server writes it into
that folder, then asks Navidrome to rescan. Off until you set it up
([`specs/add-music.md`](../specs/add-music.md) has the whole contract).

1. **Run this server where it can write to Navidrome's music folder.** On the same machine, or
   in a container with the music folder mounted read-write (the gateway's own compose file mounts
   nothing of the kind by default; add a volume such as `/srv/music:/music`).
2. **Set `BATON_IMPORT_DIRECTORY`** to a folder inside it, for example `/music/Baton Uploads`. It
   is made (mode 0755) on the first request if its parent exists. Everything Baton adds goes
   under it, as `Artist/Album/03 Title.flac`, so it never mixes with the folders you curate.
3. **Permissions.** The server's user must be able to write that folder. Files are written 0644
   and folders 0755, so Navidrome can read them even when it runs as another user; if your
   Navidrome needs group access instead, give the folder to a shared group yourself.
4. **The scan** uses this server's own `NAVIDROME_USER` and `NAVIDROME_PASSWORD` (sent token-salted),
   against `NAVIDROME_URL`; the apps send no music-server sign-in. Navidrome only lets an **admin**
   start a scan; for anyone else the file is still saved and Navidrome finds it at its next
   scheduled scan (`ND_SCANSCHEDULE`) or through its folder watcher.
5. **The same music server.** The apps offer "My library" only when `NAVIDROME_URL` names the
   music server they play from, compared by origin (scheme, host and port). If this server reaches
   Navidrome by a LAN address and the apps by a public name, they read as different servers and
   the apps keep tracks on the device instead; point `NAVIDROME_URL` at the address the apps use.

Check it with `curl -s -H "Authorization: Bearer $BATON_GATEWAY_TOKEN" http://gateway.example:8788/v1/library/import`
(`"enabled":true,"writable":true`). The start-up log says `library import: on (<folder>, max <n> MB)`.

What it guards: the bearer token on every import route, and an upload is streamed to disk only
for a caller holding it while importing is on (anything else is answered from at most 1 MB in
memory, with nothing staged); the size cap from the declared length before a byte is read; every folder and file name built from the tags with separators, `..`,
leading dots and control characters removed; a link inside the folder that leads outside it is
refused (folders are entered with `O_NOFOLLOW`); nothing is ever overwritten (the final name is
given with a hard link, which fails when the name is taken, and a taken name becomes `… (2)`); a
file is only visible under its final name once it is complete, with no empty placeholder. It never fetches a web address itself: a track added
from a link was downloaded by the app. The request log line names the route and the status,
never a tag, a path or the sign-in.

## Pointing the apps at it

- **Mac** — Settings → Remote → **Baton server**. Paste the address and token, click
  **Save token**, then **Test**.
- **iPhone** — Settings → Music Friend, set **Answers come from** to **Baton server**, then
  fill in the same two fields under **Baton server**.

Neither app needs the gateway. With no gateway configured both work exactly as they always
have; sync is an upgrade, not a dependency. The full walkthrough is in
[Shared settings between your devices](../HELP.md#shared-settings-between-your-devices).

## Running it as a service

A systemd unit, for the common case of a Linux box beside Navidrome:

```ini
[Unit]
Description=Baton gateway
After=network-online.target

[Service]
ExecStart=/opt/baton/baton-gateway
EnvironmentFile=/etc/baton/gateway.env
Restart=on-failure
User=baton

[Install]
WantedBy=multi-user.target
```

Put the variables in `/etc/baton/gateway.env` (one `KEY=value` per line) and keep that file
readable only by the service user — it holds two passwords. Build the binary with
`swift build -c release` and copy `.build/release/baton-gateway` into place.

## The second executable: `baton-share`

This package also builds `baton-share`, the service behind song links for friends outside the
LAN (`https://share.example/s/<id>#<key>`). It is a separate process and a separate container,
on purpose: this gateway holds a Navidrome password and an LLM key and stays on the LAN, while
`baton-share` faces the internet and holds no secret about anyone. What they share is the
transport.

- Contract: [`specs/song-sharing.md`](../specs/song-sharing.md). Why: [`docs/plan-song-sharing.md`](../docs/plan-song-sharing.md).
  Progress: [`docs/song-sharing-todo.md`](../docs/song-sharing-todo.md).
- Code: `Sources/BatonShareServer` (service, store, player page in `Web/`), `Sources/baton-share`.
- Deploy: `deploy/deploy-share.sh`, then `scripts/publish-site.sh` so `baton_web` routes to it.
- Settings: `deploy/share.env.example` lists every `BATON_SHARE_*` value with its default.

### Running your own share server

The apps do not select a share server for you. Run this separate service on a machine your
friends can reach over HTTPS, then enter that HTTPS origin under **Settings → About →
Sharing** on the Mac or **Settings → Sharing → Share server** on the iPhone. A Baton gateway
address is not a share-server address; the two executables answer different routes.

For a standalone Docker setup, build from the repository root with the existing pinned image:

```sh
docker build -f gateway/deploy/share.Dockerfile -t baton-share:local .
docker volume create baton-share-data
docker run --rm --user 0:0 --entrypoint /bin/sh \
  -v baton-share-data:/var/lib/baton-share baton-share:local \
  -c 'chown 10001:10001 /var/lib/baton-share && chmod 700 /var/lib/baton-share'
docker run -d --name baton-share --restart unless-stopped \
  --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
  -p 127.0.0.1:8790:8790 -v baton-share-data:/var/lib/baton-share \
  -e BATON_SHARE_PUBLIC_BASE=https://share.example \
  -e BATON_SHARE_BLOB_DELIVERY=direct baton-share:local
```

Replace `share.example` with your HTTPS host. Put a reverse proxy on that machine in front of
`127.0.0.1:8790`, forwarding the whole origin, including `/s/`, `/m/`, `/b/`, player assets and
`/v1/share/`. For example, with Caddy already installed, the site block is:

```caddyfile
share.example {
    reverse_proxy 127.0.0.1:8790
}
```

The app requires HTTPS. Keep port 8790 off the public interface and give the proxy enough
request-body capacity for the service's enabled upload kinds. `direct` makes the service
deliver encrypted blobs itself; `accel` is only for a proxy configured with the internal blob
location and a read-only data mount, as in this repository's owner-specific nginx setup.
The `deploy/deploy-share.sh` and `deploy/share.compose.yml` files target that owner's host;
they are not a general installer for another server.

Check `https://share.example/health` returns `{"ok":true}`, then use **Test** in the app's
Share server settings. Create a song link and open its full URL in a browser. The fragment
after `#` is the decryption key: do not put it in server logs or support requests. Enter the
same HTTPS address on each device you share from. Receiving a friend's link needs no server
of your own, and clearing the setting stops new uploads without losing old-link management.

Song links are enabled by default. Mixtapes, whole books and collections have their own
switches in `deploy/share.env.example`; enable only the kinds you intend to host. Keep data
on the persistent volume across restarts. This service stores ciphertext, readable preview
metadata when chosen, reactions and link activity; it does not provide backup management.
Document your own logging and retention, protect any operator/statistics credentials in a
private environment file, and keep those routes private. Never reuse a gateway or music
server password here. Restrict creation to your own installs with the allowlist below if the
server is not intended for other sharers.

### Who may make links on your share server

Out of the box, any Baton install that reaches your share server can make links on it. To keep
it to your own devices, set `BATON_SHARE_ALLOWED_SHARERS` in `share.env` to their sharer ids,
separated by commas or spaces. A sharer id is the 16-character hex id the service already stores
for each install (`sharer_id` in its database), never the install's secret. Every other install
is told "Sharing is paused for now", the same answer as `BATON_SHARE_ENABLED=0`, for songs,
mixtapes, books, albums and playlists, and it cannot extend its old links, register for reaction
notifications or enroll for private contact either. Links that already exist keep opening and
playing for anyone until they expire, listeners can still react, and their sharer can still see
and revoke them. Leave the value unset or empty for an open server; a malformed entry stops the
service at start-up rather than guessing. The start-up log line says `creators any install` or
`creators N listed`.

To find your own ids before you set the list, make a link from each of your devices (or use links
they already made), then read the ids from the database on the server by link id, the part of the
link between `/s/` (or `/m/`, `/b/`) and `#`. The key after `#` never reaches the server and is not needed:

```sh
sqlite3 -readonly <data>/share.sqlite "SELECT DISTINCT sharer_id FROM shares WHERE id IN ('<link id>', '<link id>');"
```

```sh
# Tests on Linux need Swift 6.1 or later: 6.0's XCTest discovery rejects the gateway's
# @MainActor test classes there. 6.0 still builds the binaries (the Docker images use it).
swift test                                           # gateway + share, 136 tests
node --test Tests/share-player/*.test.mjs            # the browser crypto, against the shared vectors
swift build --product baton-share
node Tests/share-player/e2e.mjs                      # a real browser plays a shared song (~45 s)
node Tests/share-player/e2e.mjs --nginx              # the same through deploy/nginx/default.conf
```

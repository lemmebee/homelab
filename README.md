# homelab

Single repo that runs and manages self-hosted apps in containers, each on its
own domain (`*.localhost` here, `*.local` from anything else on the WiFi),
behind one reverse proxy. Adding an app is a small YAML file; rolling out a new
version is one command.

## Layout

```
homelab/
├── compose.yaml        # proxy (traefik) + include: list of apps + shared network
├── traefik.yaml        # proxy static config (uses the file provider)
├── dynamic/
│   └── routes.yaml     # per-app routers + services (Host -> container)
├── Makefile            # up / down / rollout / logs helpers
├── scripts/
│   ├── mdns-aliases.sh      # publishes <app>.local for the LAN
│   ├── homelab-mdns.service # systemd unit for it (make mdns-install)
│   ├── backup.sh            # weekly per-app data archive
│   └── homelab-backup.*     # systemd service + timer for it (make backup-install)
├── .env.example        # secrets + host settings referenced by apps (copy to .env)
├── data/               # gitignored app state kept on the host (adguard config)
└── apps/
    ├── _template.yaml  # copy this to add a new app
    ├── adguard.yaml    # adguard.localhost      -> AdGuard Home (LAN DNS filtering)
    ├── blob.yaml       # blob.localhost         -> Django scratchpad (gunicorn)
    ├── entrypoint.yaml # entrypoint.localhost   -> React/Vite planner (node)
    ├── kashkul.yaml    # kashkul.localhost      -> Astro blog (node)
    ├── ouioui.yaml     # ouioui.localhost       -> FastAPI (uvicorn)
    └── tldraw.yaml     # tldraw.localhost       -> whiteboard (node)
```

App source lives in **sibling directories** of this repo
(`../entrypoint-v2`, `../kashkul`, `../ouioui`, `../blob`, `../tldraw`) and is used as each app's build
context. This repo only holds orchestration.

## How routing works

[Traefik](https://traefik.io) reads `dynamic/routes.yaml` (the **file
provider**) — one router + service per app, mapping a host to a container name
on the shared `homelab` network. Each router matches `HostRegexp(^<app>\..+$)`:
any hostname whose first label is the app name. `*.localhost` already resolves
to loopback on Linux and in browsers, so `http://ouioui.localhost` hits Traefik
on `:80`, which forwards to the ouioui container. `routes.yaml` is watched, so
edits apply live without restarting Traefik.

### From phones and other devices on the LAN

`*.localhost` only resolves on this machine. For the rest of the house the apps
answer to short **mDNS** names instead:

    http://ouioui.local        http://kashkul.local        http://entrypoint.local

`scripts/mdns-aliases.sh` publishes one `<app>.local` alias per router in
`dynamic/routes.yaml`, all pointing at this machine's LAN IP; Traefik then
routes by Host header as usual. Install it once, it then runs at boot:

```sh
make mdns-install     # copies scripts/homelab-mdns.service, enables it (sudo)
make mdns-status      # check it
```

The app list comes from `routes.yaml`, so a new app needs no edit here, just
`sudo systemctl restart homelab-mdns`. The LAN IP is looked up at runtime and
the service restarts itself if a DHCP renewal changes it, so no address is
hardcoded anywhere in this repo.

Resolving `.local` needs an mDNS client: built in on iOS, macOS and most Linux
desktops (`avahi-daemon` must be running on this host). Android does not
resolve `.local` reliably. As a fallback that works on anything with internet
DNS, [nip.io](https://nip.io) maps `*.<ip>.nip.io` back to `<ip>`:

    http://ouioui.192.168.1.19.nip.io

Apps that ship their own Host allowlist need these domains added. `kashkul`
runs the Astro dev server, whose Vite host check rejects unknown hosts with a
403; its `astro.config.mjs` allows `.localhost`, `.local` and `.nip.io` under
`vite.server.allowedHosts`.

> We use the file provider, not Traefik's docker provider, because Docker
> Engine 29 dropped the legacy API version (1.24) that Traefik's docker client
> hardcodes — the docker provider errors with "client version 1.24 is too old".
> (Alternative: set `DOCKER_MIN_API_VERSION=1.24` on the docker daemon and use
> container labels instead. The file provider avoids touching the daemon.)

Traefik dashboard: http://traefik.localhost

## Ad blocking (AdGuard Home)

`adguard` runs [AdGuard Home](https://adguard.com/adguard-home/overview.html) as
the DNS server for the whole house. Any device that resolves through it gets ads,
trackers and telemetry dropped at the DNS layer, with nothing installed on the
device itself. Admin UI: http://adguard.localhost (`adguard.local` from the LAN).

Filter lists enabled: AdGuard DNS filter, AdGuard Tracking Protection, AdAway,
Peter Lowe's list, and HaGeZi Multi PRO. Upstreams are Quad9 and Cloudflare over
DNS-over-HTTPS, so the ISP no longer sees the queries.

### Port 53 and systemd-resolved

`systemd-resolved` already owns `127.0.0.53:53` on this host, and a wildcard
`0.0.0.0:53` bind collides with it. So the container publishes port 53 on the
host's **LAN address only**, taken from `DNS_BIND_IP` in `.env`:

```sh
make dns-ip     # prints the DNS_BIND_IP= line to paste into .env
make dns-test   # sanity check: a normal name resolves, a known ad domain does not
```

Give this machine a **DHCP reservation** on the router, otherwise a new lease
changes the address and both `.env` and every client's DNS setting go stale.

### Pointing devices at it

**Whole network, one change**: in the router admin (`http://192.168.1.254`),
set the DHCP-advertised DNS server to this host's LAN IP and remove the others.
Every phone, laptop and TV picks it up on its next lease renewal. If the router
refuses to advertise a LAN DNS server, set it per device instead (WiFi settings
→ configure DNS → manual).

**This host**: send `systemd-resolved` upstream to AdGuard, on whichever
NetworkManager connection holds the default route:

```sh
sudo nmcli con mod "Wired connection 1" ipv4.dns "192.168.1.19" ipv4.ignore-auto-dns yes
sudo nmcli con up "Wired connection 1"
resolvectl status | grep -A2 'DNS Servers'
```

Undo with `ipv4.ignore-auto-dns no` and an empty `ipv4.dns`.

Note the coupling: with the host resolving through the container, `make down`
leaves this machine without DNS. `restart: unless-stopped` covers reboots, but
keep that in mind before stopping the stack.

### What this does not block: YouTube ads

DNS filtering cannot remove YouTube ads. YouTube serves ad segments from the
same `googlevideo.com` hosts, over the same TLS connection, as the video itself,
so there is no hostname to block that does not also break playback. This is a
limit of every DNS blocker (AdGuard Home, Pi-hole, NextDNS), not of this setup.

Removing YouTube ads needs a client-side blocker, one per device:

| Device            | What works                                                       |
|-------------------|------------------------------------------------------------------|
| Desktop browser   | [uBlock Origin](https://github.com/gorhill/uBlock) (Firefox best) |
| Android           | Firefox + uBlock Origin, or [NewPipe](https://newpipe.net) / Grayjay |
| iOS / iPadOS      | Brave browser, or Safari + the AdGuard content blocker            |
| Android TV / Fire | [SmartTube](https://github.com/yuliskov/SmartTube)                |

AdGuard Home still earns its keep everywhere else: ads and trackers in other
apps, on smart TVs, in games, and on every website, including sites where a
browser extension is not an option.

## Prerequisites

Docker Engine + compose plugin. Not installed on this machine yet — on CachyOS/Arch:

```sh
sudo pacman -S docker docker-compose
sudo systemctl enable --now docker
sudo usermod -aG docker $USER   # then re-login so `docker` works without sudo
```

## Usage

```sh
cp .env.example .env      # fill DEEPL_API_KEY, DNS_BIND_IP (see `make dns-ip`)
make up                   # build + start proxy and all apps
make ps                   # status
make logs app=kashkul     # tail one app (omit app= for all)
```

Then open:

| App        | This machine                | Phone / LAN              |
|------------|-----------------------------|--------------------------|
| adguard    | http://adguard.localhost    | http://adguard.local     |
| blob       | http://blob.localhost       | http://blob.local        |
| entrypoint | http://entrypoint.localhost | http://entrypoint.local  |
| kashkul    | http://kashkul.localhost    | http://kashkul.local     |
| ouioui     | http://ouioui.localhost     | http://ouioui.local      |
| tldraw     | http://tldraw.localhost     | http://tldraw.local      |
| traefik    | http://traefik.localhost    | http://traefik.local     |

## Rollout a new version

Pull/edit the app source in its sibling dir, then rebuild just that app with
zero downtime for the others:

```sh
make rollout app=ouioui
```

This rebuilds the image and recreates only that container.

## Backups

`scripts/backup.sh` archives every app's data once a week and keeps the **last
7 archives** per app. Each app's backups land in a `backups/` dir next to that
app's source (`../blob/backups/`, `../ouioui/backups/`, `../kashkul/backups/`),
so an app and its data stay together. `adguard` is the exception: it is a
pulled image with no source repo, so its backups live here in `./backups/`.
Every `backups/` dir gets a self-ignoring `.gitignore`, so archives never show
up in `git status`.

What gets archived is read from the containers themselves: **every read-write
mount** a container has, named volume or bind mount. Nothing to keep in sync
per app. Read-only mounts are skipped (they are inputs, not state). A container
that is currently down is still archived, its data is on disk either way.

Each running app is **stopped for the few seconds its archive takes**, then
started again, so a SQLite database is never copied mid-write. Apps that were
already stopped stay stopped, and a run killed midway restarts whatever it had
stopped before exiting.

The timer fires Sunday at 04:00 plus a random delay of up to 15 minutes, so
the apps do not all contend with whatever else runs at exactly 04:00. If the
machine was off when a run was due, `Persistent=true` runs it once shortly
after the next boot. The whole run takes a handful of seconds.

```sh
make backup-install   # install + enable the weekly timer (once, needs sudo)
make backup           # run one now
make backup-status    # next run + last result
```

Logs live in the journal, but only for runs systemd started: a manual
`sudo scripts/backup.sh` prints to your terminal and is not recorded. To
exercise the real thing, start the unit instead of the script:

```sh
sudo systemctl start homelab-backup.service   # run it the way the timer does
journalctl -u homelab-backup.service -n 50    # last run
journalctl -u homelab-backup.service -f       # follow live
```

Archives are named `<app>-YYYYmmdd-HHMMSS.tar.gz`, with one top-level dir per
mount, named after the mount's path inside the container (`/data` →
`data/`, `/app/src/content` → `app_src_content/`).

To restore, stop the app and unpack each archive dir back over the host path
that mount came from. Ask the container where that is, it is the same lookup
the backup does:

```sh
docker inspect -f '{{range .Mounts}}{{if .RW}}{{.Destination}} = {{.Source}}
{{end}}{{end}}' kashkul
# /app/public/media = /home/lemmebee/sources/kashkul/public/media
# /app/src/content  = /home/lemmebee/sources/kashkul/src/content
```

Turn each `Destination` into its archive dir the way the script does (drop the
leading `/`, swap the rest for `_`), then extract that dir into the matching
`Source`. Always unpack somewhere harmless first and look at it.

```sh
tar -tzf ../kashkul/backups/kashkul-20260803-040000.tar.gz | head   # what is in there
```

A bind mount restores straight onto the host path, no root needed if you own it:

```sh
docker stop kashkul
tar -xzf ../kashkul/backups/kashkul-20260803-040000.tar.gz \
  -C /home/lemmebee/sources/kashkul/src/content \
  --strip-components=1 app_src_content
docker start kashkul
```

A named volume lives under `/var/lib/docker/volumes/<volume>/_data`, which is
root-owned, so that one needs `sudo`:

```sh
docker stop blob
sudo tar -xzf ../blob/backups/blob-20260803-040000.tar.gz \
  -C /var/lib/docker/volumes/homelab_blob-data/_data \
  --strip-components=1 data
docker start blob
```

Both commands **merge** into what is already there rather than replacing it.
To restore a mount to exactly its archived state, empty the target first.

The script needs root (named-volume data under `/var/lib/docker/volumes` is
root-owned), which is why `make backup` calls `sudo`.

## Add a new app

1. `cp apps/_template.yaml apps/myapp.yaml`
2. Edit it: replace `NAME` with the app slug, set build `context` (its source
   dir).
3. Add `- apps/myapp.yaml` to the `include:` list in `compose.yaml`.
4. Add a router + service for it in `dynamic/routes.yaml` (copy an existing
   pair; point the service url at `http://myapp:<port>`).
5. `make rollout app=myapp` → live at `http://myapp.localhost`.
6. `sudo systemctl restart homelab-mdns` → also live at `http://myapp.local`
   for the rest of the LAN.
7. If the app keeps data, add it to `APPS` in `scripts/backup.sh` so it gets
   archived weekly. Its mounts are picked up automatically; the list only says
   which directory owns its `backups/`.

If the app has no Dockerfile, add one to its source dir first (see
`../entrypoint-v2/Dockerfile` for a vite-build-then-node-serve example).

## Notes

- **ouioui** stores its SQLite DB in a named volume (`ouioui-data`, mounted at
  `/data`), so data survives rebuilds. Reads `DEEPL_API_KEY` from `.env`.
- **kashkul** bind-mounts its content/media from the source tree so the admin
  editor writes back to your working copy. Runs Astro in dev mode (its current
  Dockerfile).
- **entrypoint** is built by vite and served by its own node process, which
  keeps plans, pipelines, custom types and the saved location in one
  `state.json` in the `entrypoint-data` volume at `/data`. It used to be a
  static nginx build with everything in the browser's localStorage, which meant
  a phone and a laptop saw two different schedules; the server is now the only
  copy. A browser still holding the old localStorage data hands it over once,
  the first time it loads against an empty volume.
- **blob** keeps its SQLite DB, uploads, generated thumbnails and signing key
  in the `blob-data` named volume at `/data`. Nothing about it lives in the
  image, so `make rollout app=blob` is safe and `make clean` is not.
- **tldraw** is a self-hosted whiteboard. There is no official one: upstream
  ships a React SDK whose multiplayer backend targets Cloudflare, so
  `../tldraw` wraps it in a small node server that keeps the drawing on the
  server rather than in one browser. The snapshot and any pasted images live
  in the `tldraw-data` volume at `/data`. Set `TLDRAW_LICENSE_KEY` in `.env`
  to drop the "get a license" notice; it is a build arg, so it needs
  `make rollout app=tldraw` rather than a restart.
- **adguard** keeps its config and query log in `./data/adguard` (bind mount,
  gitignored), so `make clean` does not wipe the filter setup. It is the only
  app that publishes a host port besides traefik.
- `make clean` removes volumes and **destroys app data** — use with care.

# Reqtra Deployment

| Component | Domain | Serves |
|---|---|---|
| Frontend (Vite/React SPA) | `reqtra.skolio.online` | static files from `/var/www/reqtra` |
| Backend (Go + MongoDB Atlas) | `api.reqtra.skolio.online` | nginx → `127.0.0.1:5050` |

Server: `rajan@skolio` (`34.180.36.58`), key `~/keys/googleDev`.

The backend listens on **5050**, set via `PORT` in `/etc/reqtra/api.env`. Other
services on this box use other ports — don't change it without also updating the
`upstream reqtra_api` block in the nginx config.

---

## Day-to-day: deploying

Everything is built **on your machine** and pushed. The server needs no Go or
Node toolchain, and no source is uploaded.

```bash
./deploy/push.sh          # api + web
./deploy/push.sh api      # backend only
./deploy/push.sh web      # frontend only
```

What it does:

1. Cross-compiles the Go API for `linux/amd64` (static binary, no CGO)
2. Builds the Vite bundle using `Frontend/.env.production`
3. `scp`s both to the server
4. Installs the binary as `reqtra:reqtra`, restarts `reqtra-api`
5. Swaps `dist/` into `/var/www/reqtra`, reloads nginx
6. Curls both endpoints and prints the HTTP codes

Overrides: `REQTRA_REMOTE=user@host`, `REQTRA_SSH_KEY=/path/to/key`, or pass the
host as the 2nd arg (`./deploy/push.sh all rajan@1.2.3.4`).

The script aborts if the service's `ExecStart` doesn't match the path it just
installed to — otherwise a restart silently reruns the *old* binary and the
deploy appears to succeed while changing nothing.

`deploy/deploy.sh` is the alternative flow that builds **on the server** after a
`git pull`. It needs Go + Node installed there. Use `push.sh` unless you have a
reason not to.

---

## Files in this directory

| File | Installs to | Purpose |
|---|---|---|
| `SETUP-FROM-SCRATCH.md` | — | standing up a brand-new server, step by step |
| `push.sh` | — | build locally, upload, restart (**the normal flow**) |
| `deploy.sh` | — | alternative: build on the server after `git pull` |
| `reqtra` | `/etc/nginx/sites-available/reqtra` | both vhosts, one file |
| `reqtra-api.service` | `/etc/systemd/system/` | systemd unit |
| `api.env.example` | `/etc/reqtra/api.env` | env template (secrets — never commit) |

---

## First-time server setup

Already done on the current box. Kept for rebuilding from scratch.

### 1. DNS

Both A records point at the server:

```
reqtra.skolio.online.       A   34.180.36.58
api.reqtra.skolio.online.   A   34.180.36.58
```

Verify before running certbot — it validates over HTTP and has a strict rate
limit (5 failures/hour):

```bash
dig +short reqtra.skolio.online
dig +short api.reqtra.skolio.online
curl -s ifconfig.me; echo      # all three must match
```

### 2. Prerequisites

```bash
sudo apt update
sudo apt install -y nginx certbot python3-certbot-nginx
```

Go and Node are only needed if you use `deploy.sh` (build-on-server). With
`push.sh` they aren't.

### 3. Service user and directories

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin reqtra
sudo mkdir -p /opt/reqtra/backend /var/www/reqtra /var/www/certbot /etc/reqtra
sudo chown -R reqtra:reqtra /opt/reqtra
```

### 4. Environment file

```bash
sudo cp deploy/api.env.example /etc/reqtra/api.env
openssl rand -base64 48                 # paste as JWT_SECRET
sudo nano /etc/reqtra/api.env
sudo chown root:reqtra /etc/reqtra/api.env
sudo chmod 0640 /etc/reqtra/api.env
sudo cat /etc/reqtra/api.env             # confirm it is NOT empty
```

Required keys: `PORT=5050`, `MONGO_URI`, `DB_NAME`, `JWT_SECRET`.

systemd env files take **no surrounding quotes** and do no shell expansion.
URL-encode special characters in the Atlas password (`@` → `%40`).

**Atlas:** add the server's public IP under Network Access, or the startup ping
fails and `main.go` calls `log.Fatal`.

### 5. systemd

```bash
sudo cp deploy/reqtra-api.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable reqtra-api
sudo systemctl is-enabled reqtra-api     # must print "enabled"
```

Don't start it until the binary exists — `push.sh api` handles that.

### 6. nginx

```bash
sudo cp deploy/reqtra /etc/nginx/sites-available/reqtra
sudo ln -sf /etc/nginx/sites-available/reqtra /etc/nginx/sites-enabled/reqtra
sudo rm -f /etc/nginx/sites-enabled/default
```

### 7. Certificates

One certificate covers **both** domains as SANs, stored under
`/etc/letsencrypt/live/reqtra.skolio.online/`. Both server blocks point at that
same path — there is no separate `api.` directory.

Chicken-and-egg on a fresh box: certbot needs nginx running to serve the
challenge, but nginx won't start without the certs. Comment out both
`listen 443` blocks (keep the port-80 one), then:

```bash
sudo nginx -t && sudo systemctl reload nginx

sudo certbot certonly --webroot -w /var/www/certbot \
  -d reqtra.skolio.online -d api.reqtra.skolio.online \
  --agree-tos -m rajang797@gmail.com --no-eff-email
```

Uncomment the 443 blocks, then `sudo nginx -t && sudo systemctl reload nginx`.

Renewal is automatic via `certbot.timer`. Check with
`sudo certbot renew --dry-run`.

### 8. Firewall

```bash
sudo ufw allow OpenSSH
sudo ufw allow 'Nginx Full'
sudo ufw enable
```

Allow OpenSSH **before** enabling, or you lock yourself out. On GCE, ports
80/443 must also be open in the VPC firewall rules — ufw alone isn't enough.

Port 5050 stays closed to the internet; the backend binds loopback only and is
reached through nginx.

---

## Verifying

```bash
curl -i https://api.reqtra.skolio.online/check
curl -I https://reqtra.skolio.online
sudo systemctl status reqtra-api --no-pager
sudo journalctl -u reqtra-api -f
```

In the browser, confirm no CORS errors. The Go middleware echoes the request
`Origin` and sets `Access-Control-Allow-Credentials: true`; nginx deliberately
adds no CORS headers of its own, because duplicate
`Access-Control-Allow-Origin` headers cause browsers to reject the response.

---

## Design notes

**Why the binary is built locally.** `push.sh` cross-compiles a static
`linux/amd64` ELF with `CGO_ENABLED=0`. Nothing but the binary crosses the wire,
so the server carries no toolchain and no source.

**Why `stop` → install → `start`, not `restart`.** Overwriting a running
executable fails with `ETXTBSY`.

**Why the frontend swaps through a staging directory.** `dist/` is unpacked
beside the web root and moved into place, so the site is never half-written
mid-deploy and stale hashed assets from the previous build are dropped rather
than accumulating.

**Why `index.html` is served `no-cache`.** Vite content-hashes everything under
`/assets/`, which is cached immutably for a year. If `index.html` were cached
too, returning users would keep loading a stale document referencing asset files
that no longer exist.

**Why secrets live in `/etc/reqtra/api.env`.** `main.go` calls
`godotenv.Load()`, which reads `./.env` relative to the working directory, but
all config is read through `os.Getenv` — so systemd's `EnvironmentFile` supplies
it without any `.env` on disk. The file is root-owned `0640`, readable by the
`reqtra` group only.

---

## Common issues

**502 Bad Gateway** — backend is down:
`sudo journalctl -u reqtra-api -n 50 --no-pager`. Usually a bad `MONGO_URI` or
the server's IP missing from the Atlas allowlist.

**API responses look wrong / unfamiliar JSON** — nginx may be proxying to a
different service. Check what actually holds the port:
`sudo ss -tlnp | grep :5050`.

**Frontend calls `localhost`** — the build didn't pick up
`Frontend/.env.production`. Vite inlines env vars at build time, so rebuild with
`./deploy/push.sh web`; restarting nothing will fix it.

**404 on refresh of a deep route** — SPA fallback missing. Confirm
`try_files $uri $uri/ /index.html` is present in the frontend server block.

**Blank page after deploy** — stale cached `index.html` referencing deleted
asset hashes. Hard-reload once.

**Deploy "succeeds" but nothing changes** — `push.sh` guards against this by
comparing the unit's `ExecStart` to the install path. If you see the ABORT
message, the systemd unit and the script disagree about where the binary lives.

**nginx fails with "cannot load certificate"** — a server block points at a
cert directory that doesn't exist. Both blocks should reference
`/etc/letsencrypt/live/reqtra.skolio.online/`. Check with
`sudo certbot certificates`.

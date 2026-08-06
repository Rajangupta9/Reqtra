# Reqtra — Setup From Scratch

Standing up Reqtra on a brand-new Linux server, start to finish.

Follow the steps in order. Each one ends with a check — if a check fails, stop
and fix it there. Most confusing failures later are caused by skipping a check
earlier.

**What you end up with**

| Component | Domain | Serves |
|---|---|---|
| Frontend (Vite/React SPA) | `reqtra.skolio.online` | static files from `/var/www/reqtra` |
| Backend (Go + MongoDB Atlas) | `api.reqtra.skolio.online` | nginx → `127.0.0.1:5050` |

**Before you begin**

- A server running Ubuntu/Debian, with a public IP and SSH access
- A login user with `sudo`
- SSH working from your machine: `ssh -i ~/keys/googleDev rajan@skolio`
- Control of DNS for the two domains
- A MongoDB Atlas cluster and its connection string

The backend listens on **5050**. If other services share the box, confirm that
port is free before you start (Step 4 checks this).

---

## Step 1 — DNS

Point both records at the server:

```
reqtra.skolio.online.       A   <SERVER_IP>
api.reqtra.skolio.online.   A   <SERVER_IP>
```

**Check** — on the server, all three must print the same IP:

```bash
curl -s ifconfig.me; echo
dig +short reqtra.skolio.online
dig +short api.reqtra.skolio.online
```

Do not continue until they match. Let's Encrypt validates over HTTP and limits
you to 5 failures per hour, so a wrong record here costs real time.

---

## Step 2 — Packages

```bash
sudo apt update
sudo apt install -y nginx certbot python3-certbot-nginx
```

That's all the server needs. Go and Node are **not** required — builds happen on
your machine and only compiled artifacts are uploaded.

**Check**

```bash
nginx -v && certbot --version
```

---

## Step 3 — User and directories

The API runs as an unprivileged system account that cannot log in.

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin reqtra
sudo mkdir -p /opt/reqtra/backend /var/www/reqtra /var/www/certbot /etc/reqtra
sudo chown -R reqtra:reqtra /opt/reqtra
```

**Check**

```bash
id reqtra && ls -ld /opt/reqtra/backend /var/www/reqtra /etc/reqtra
```

---

## Step 4 — Confirm port 5050 is free

```bash
sudo ss -tlnp | grep :5050 || echo "5050 FREE"
```

If something already holds it, either stop that service or pick another port —
and then change `PORT` in Step 5 **and** the `upstream` block in Step 7 to match.
Those two must always agree.

---

## Step 5 — Environment file

This is the step most likely to bite you. An empty or partial file here fails in
a way that looks like a network problem.

Generate a secret:

```bash
openssl rand -base64 48
```

Write the file:

```bash
sudo tee /etc/reqtra/api.env > /dev/null <<'EOF'
PORT=5050
MONGO_URI=PASTE_ATLAS_URI_HERE
DB_NAME=reqtra
JWT_SECRET=PASTE_GENERATED_SECRET_HERE
EOF

sudo nano /etc/reqtra/api.env     # replace both placeholders
```

Rules for systemd env files:

- **No surrounding quotes** on values
- No shell expansion — `$` is literal
- URL-encode special characters in the Atlas password (`@` → `%40`)

Lock it down:

```bash
sudo chown root:reqtra /etc/reqtra/api.env
sudo chmod 0640 /etc/reqtra/api.env
```

**Check** — must show four populated lines, no placeholders left:

```bash
sudo cat /etc/reqtra/api.env
```

### Atlas allowlist

In the Atlas console → **Network Access** → add the server's public IP
(`curl -s ifconfig.me`).

Miss this and the backend fails its startup ping, `main.go` calls `log.Fatal`,
and systemd restart-loops the service.

---

## Step 6 — systemd unit

From your machine, copy the unit up:

```bash
scp -i ~/keys/googleDev deploy/reqtra-api.service rajan@skolio:/tmp/
```

On the server:

```bash
sudo install -m 0644 /tmp/reqtra-api.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable reqtra-api
```

**Check** — must print `enabled`:

```bash
sudo systemctl is-enabled reqtra-api
```

Do **not** start it yet; the binary doesn't exist until Step 9.

---

## Step 7 — nginx config

From your machine:

```bash
scp -i ~/keys/googleDev deploy/reqtra rajan@skolio:/tmp/
```

On the server:

```bash
sudo install -m 0644 /tmp/reqtra /etc/nginx/sites-available/reqtra
sudo ln -sf /etc/nginx/sites-available/reqtra /etc/nginx/sites-enabled/reqtra
sudo rm -f /etc/nginx/sites-enabled/default
```

`sudo nginx -t` **will fail right now** — the `listen 443` blocks reference
certificates that don't exist yet. That's expected; Step 8 resolves it.

---

## Step 8 — TLS certificates

Chicken-and-egg: certbot needs nginx running to serve the ACME challenge, but
nginx won't start without certificates. Break it by temporarily disabling TLS.

**8a. Comment out both `listen 443` blocks**, keeping the port-80 block (that's
what serves the challenge):

```bash
sudo cp /etc/nginx/sites-available/reqtra /etc/nginx/sites-available/reqtra.full
sudo sed -i '/^# --- Frontend/,$ s/^/#/' /etc/nginx/sites-available/reqtra
sudo nginx -t && sudo systemctl reload nginx
```

`nginx -t` should now pass.

**8b. Issue the certificate** — one cert covering both domains:

```bash
sudo certbot certonly --webroot -w /var/www/certbot \
  -d reqtra.skolio.online -d api.reqtra.skolio.online \
  --agree-tos -m rajang797@gmail.com --no-eff-email
```

**8c. Find out where it landed:**

```bash
sudo certbot certificates
sudo ls /etc/letsencrypt/live/
```

Both domains normally end up as SANs on **one** certificate stored under
`reqtra.skolio.online/`. There is then no separate `api.reqtra.skolio.online/`
directory — and the shipped config references one, so point both server blocks
at the shared path:

```bash
sudo cp /etc/nginx/sites-available/reqtra.full /etc/nginx/sites-available/reqtra
sudo sed -i 's|live/api\.reqtra\.skolio\.online/|live/reqtra.skolio.online/|g' \
  /etc/nginx/sites-available/reqtra
```

Skip that `sed` and nginx fails with
`cannot load certificate ... No such file or directory`.

**Check**

```bash
sudo nginx -t && sudo systemctl reload nginx
curl -I http://reqtra.skolio.online
```

Expect `301 Moved Permanently` → `https://`.

Renewal is automatic via `certbot.timer`. Verify with
`sudo certbot renew --dry-run`.

---

## Step 9 — Deploy the application

From **your machine**, in the repo root:

```bash
chmod +x deploy/push.sh
./deploy/push.sh
```

This cross-compiles the Go binary for `linux/amd64`, builds the Vite bundle,
uploads both, installs and starts the service, publishes `dist/` to the web
root, and reloads nginx.

If the API fails to start, the script prints the last 40 journal lines — that
output names the cause. `MONGO_URI` and the Atlas allowlist account for most of
them.

---

## Step 10 — Firewall

```bash
sudo ufw allow OpenSSH
sudo ufw allow 'Nginx Full'
sudo ufw enable
```

Allow OpenSSH **before** enabling, or you lock yourself out of the server.

On GCE/AWS, the cloud firewall is separate: ports 80 and 443 must also be open
in the VPC firewall rules. ufw alone is not enough.

Port 5050 stays closed to the internet. The backend binds loopback only and is
reached through nginx.

---

## Step 11 — Final verification

```bash
curl -i https://api.reqtra.skolio.online/check
curl -I https://reqtra.skolio.online
sudo systemctl status reqtra-api --no-pager
```

Expected:

- `/check` returns your Go health response
- The frontend returns `200` with `content-type: text/html`
- The service shows `active (running)`

Then open `https://reqtra.skolio.online` in a browser and check the console for
CORS errors. The Go middleware echoes the request `Origin` and sets
`Access-Control-Allow-Credentials: true`; nginx deliberately adds no CORS
headers, since duplicate `Access-Control-Allow-Origin` headers make browsers
reject the response outright.

---

## Ongoing deploys

Once set up, deploying is one command from your machine:

```bash
./deploy/push.sh          # api + web
./deploy/push.sh api      # backend only
./deploy/push.sh web      # frontend only
```

Steps 1–8 and 10 are one-time. Only Step 9 repeats.

---

## Troubleshooting

**502 Bad Gateway** — the backend isn't running:

```bash
sudo systemctl status reqtra-api --no-pager
sudo journalctl -u reqtra-api -n 50 --no-pager
```

**`connection refused` in the journal** — Atlas is rejecting the server. Confirm
the IP is on the Network Access allowlist and `MONGO_URI` is correct.

**Service restart-loops** — usually an empty or malformed `/etc/reqtra/api.env`.
Re-check Step 5; with no `MONGO_URI` the app falls back to a local Mongo that
isn't there and exits.

**`status=203/EXEC`** — the binary is missing from
`/opt/reqtra/backend/reqtra-api`. Run `./deploy/push.sh api`.

**Unfamiliar JSON from the API** — nginx may be proxying to a different service.
Check who owns the port: `sudo ss -tlnp | grep :5050`.

**nginx: `cannot load certificate`** — a server block points at a cert directory
that doesn't exist. See Step 8c.

**Frontend calls `localhost`** — the build didn't pick up
`Frontend/.env.production`. Vite inlines env vars at build time, so rebuild with
`./deploy/push.sh web`.

**404 on refreshing a deep route** — SPA fallback missing. The frontend server
block needs `try_files $uri $uri/ /index.html`.

**Blank page after a deploy** — a cached `index.html` referencing deleted asset
hashes. Hard-reload once.

**Deploy reports success but nothing changed** — `push.sh` compares the unit's
`ExecStart` against its install path and aborts on a mismatch. If you see that
ABORT, the systemd unit and the script disagree about where the binary lives.

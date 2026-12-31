# Homeserver (`tars`)

Single-node Docker Compose homeserver behind double NAT, running on **Ubuntu Server 26.04.1 LTS** (`i5-6500`, `16 GB` RAM, `512 GB` SATA III SSD).

- **Public services (`*.kugelblitz.cc`):** exposed via **Cloudflare Tunnel** (`cloudflared`) → **Traefik v3** (`web:80`), protected by **Authelia** (ForwardAuth / OIDC).
- **Internal services (`*.int.kugelblitz.cc`):** LAN-only on **`192.168.1.67:443`** (`websecure`), using a Let's Encrypt production DNS-01 wildcard cert (`no auth`).
- **Backups:** weekly encrypted **`restic`** snapshots → **Cloudflare R2** free tier (`tars-backups`).
- **Monitoring & alerts:** Prometheus + Grafana + cAdvisor + exporters + bare-metal `node_exporter`, with alerts split between external **`ntfy.sh`** and self-hosted **`ntfy.kugelblitz.cc`**.

## Architecture

```text
Internet ──► Cloudflare Edge (TLS) ──► cloudflared ──► traefik:80  [web]       ──► Public apps (Authelia)
LAN      ──► 192.168.1.67:443      ──────────────────► traefik:443 [websecure] ──► *.int apps (no auth)
LAN      ──► 192.168.1.67:8080     ──────────────────► traefik dashboard
```

- **Networks:** shared bridge `backbone-network` (`172.20.0.0/16`, `traefik` pinned at `172.20.0.250`), plus isolated networks keeping untrusted/privileged containers off `backbone-network`: `karakeep-browser`, `karakeep-search` (`internal`), and `monitoring-internal` (`internal`).
- **Security & rate limiting:** `security-headers` enforces HSTS (`forceSTSHeader: true`); tunnel-only chains use `rate-limit-cf@file` keyed on `Cf-Connecting-Ip`; `ufw` allows only `22`, `443`, `8080` from `192.168.1.0/24` and `172.20.0.1:9100` from `172.20.0.0/16`.
- **SSD-friendly defaults:** stdout `INFO` logs (Docker caps `json-file` at `10m × 3`), `journald` capped at `150M`, Redis AOF disabled (`save 3600 1`), `MEILI_NO_ANALYTICS=true`, `smartd` 24h poll, `sysstat` & collector timers disabled, Prometheus `15d`/`2GB` + WAL compression (30s scrape).

## Stacks

| Stack | Services (Pinned Tags) | Route / Access | Persistent Data | Backed Up to R2 |
| --- | --- | --- | --- | --- |
| `ingress` | `cloudflared:2026.12.2`, `traefik:v3.8.3`, `whoami:v1.12.0` | `traefik.int.kugelblitz.cc`, `192.168.1.67:8080`, `whoami.kugelblitz.cc` | `/srv/data/traefik/certs/acme.json` | Yes |
| `dbs` | `postgres:18.7-trixie`, `redis:8.8.6-alpine` | Private on `backbone-network` only | `/srv/data/postgres`, vol `redis_data` | `pg_dumpall.sql.gz` (skip Redis) |
| `auth` | `authelia:4.39.28` | `auth.kugelblitz.cc` (Postgres + Redis) | `/srv/data/authelia` (config, users, `secrets/`) | Yes |
| `karakeep` | `karakeep:0.36.0`, `karakeep-chrome:release`, `meilisearch:v1.60.2` | `karakeep.kugelblitz.cc` (Authelia OIDC + R2 assets + Gemini `3.1-flash-lite`) | `/srv/data/karakeep/db.db`, vol `meilisearch_data` | `db.db` (skip `queue.db`, Meilisearch) |
| `monitoring` | `prometheus:v3.17.0`, `grafana:13.4.1`, `cadvisor:v0.62.0`, `postgres-exporter:v0.21.1`, `redis-exporter:v1.101.1` | `prometheus.int.kugelblitz.cc` (LAN), `grafana.kugelblitz.cc` (Authelia SSO) | `/srv/data/grafana/grafana.db`, vol `prometheus_data` | `grafana.db` (dashboards in Git; skip TSDB & plugins) |
| `ntfy` | `ntfy:v2.41.0` | `ntfy.kugelblitz.cc` (`deny-all` built-in auth, WebSocket/SSE) | `/srv/data/ntfy/user.db` | `user.db` (skip `cache.db`) |

> **Routing rule:** Public routers use `entrypoints: web` **only** (Cloudflare terminates edge TLS — never add `websecure` or redirect `web → websecure`). Internal routers use `entrypoints: websecure` **only** with `lan-chain@file` (explicitly bypassed in Authelia).

## Notification Split

| Channel | Failure Domain | What Routes Here |
| --- | --- | --- |
| **External `ntfy.sh`** (`/usr/local/bin/notify-ntfy`) | Independent of `tars` | `smartd` SSD alerts, `restic` backup failures, Grafana `critical`/`warning` alerts (`Target Down`, `Disk >80%/90%`, `RAM >90%`, `CPU >85%`, `Temp >70°C`, `Cloudflared HA <4`, `Container OOM Killed`) |
| **Self-hosted `ntfy.kugelblitz.cc`** (`/usr/local/bin/notify-local` or `http://ntfy:8080`) | Local / routine | `tars-alerts` (`fail2ban` bans), `tars-events` (Grafana `info` container restarts, daily `reboot-required`, weekly digest, `restic` backup successes), `tars-apps` (future automations) |

## Repository Layout

```text
homeserver/
├── .env.example                    # Shared defaults (TZ, PUID/PGID, ROOT_FQDN, PRIVATE_FQDN, DATA_DIR)
├── Makefile                        # validate, init-data, up-*, down-*, restart-*, logs-*, pull-all, ps, pg-dump
├── scripts/backup/                 # Weekly restic -> R2 script, r2.env.example, systemd service & timer
└── stacks/
    ├── ingress/                    # cloudflared, traefik (+ dynamic/middlewares.yaml), whoami
    ├── dbs/                        # postgres (+ postgres/init/), redis
    ├── auth/                       # authelia (+ config/*.example)
    ├── karakeep/                   # karakeep, chrome, meilisearch
    ├── monitoring/                 # prometheus, grafana (dashboards/ & provisioning/), cadvisor, exporters
    └── ntfy/                       # ntfy (+ server.yml)
```

## Backups (`scripts/backup/`)

Weekly encrypted `restic` backups run via **`tars-backup.timer`** (Sundays `03:30 UTC` / `09:00 IST`, `Persistent=true`, `IOSchedulingClass=idle`, retention `8 weekly / 6 monthly`).

- **Backed up:** `pg_dumpall.sql.gz`, online SQLite snapshots (`karakeep.db`, `grafana.db`, `ntfy-user.db`), `/srv/data/authelia/`, `/srv/data/traefik/certs/acme.json`, and all `.env` files.
- **Excluded:** raw `/srv/data/postgres`, `grafana/plugins`, `queue.db`, `cache.db`, Redis, Meilisearch, Prometheus TSDB, Karakeep assets (stored directly in R2).
- **Secrets:** `/etc/restic/r2.env` (`chmod 600`). Keep `RESTIC_PASSWORD` in your password manager — snapshots cannot be decrypted without it.

```bash
# Manual backup run / inspect snapshots
sudo /usr/local/sbin/tars-backup.sh
sudo bash -c 'set -a; source /etc/restic/r2.env; set +a; restic snapshots'
```

## Fresh Setup on `tars`

1. **Create directories & `.env` files** (never commit `.env` or secrets):
   ```bash
   cd ~/homeserver
   cp .env.example .env
   make init-data
   for s in ingress dbs auth karakeep monitoring ntfy; do
     cp "stacks/$s/.env.example" "stacks/$s/.env"
     chmod 600 "stacks/$s/.env"
   done
   ```
   Fill in Cloudflare Tunnel token, `CF_DNS_API_TOKEN` (`Zone:DNS:Edit` + `Zone:Zone:Read`), DB/Redis/Karakeep/Grafana/ntfy secrets, and optional R2 + Gemini keys in `stacks/karakeep/.env`.

2. **Bootstrap Authelia** under `/srv/data/authelia/` (see `stacks/auth/config/*.example` for secret filenames; match `postgres_password` and `redis_password` to `stacks/dbs/.env`, generate `oidc_jwks.pem` + random secrets + argon2 user hash + Karakeep PBKDF2 client secret hash, `chmod 600`).

3. **Validate & start:**
   ```bash
   make validate
   make up-all
   make ps
   ```

4. **Cloudflare routing:**
   - Wildcard CNAME `*.kugelblitz.cc` → Tunnel `tars` (proxied, **Always Use HTTPS** ON) routing to `HTTP` → `traefik:80`.
   - `*.int.kugelblitz.cc` → `192.168.1.67` (DNS-only or local/Tailscale DNS).
   - Traefik ACME defaults to Let's Encrypt **staging** in `stacks/ingress/.env.example`; once DNS-01 passes, truncate `acme.json`, set `ACME_CA_SERVER=https://acme-v02.api.letsencrypt.org/directory`, and run `make up-ingress`.

5. **Install backup timer:**
   ```bash
   sudo install -m 0750 scripts/backup/backup.sh /usr/local/sbin/tars-backup.sh
   sudo install -m 0644 scripts/backup/tars-backup.service scripts/backup/tars-backup.timer /etc/systemd/system/
   sudo mkdir -p /etc/restic && sudo chmod 700 /etc/restic
   sudo install -m 0600 scripts/backup/r2.env.example /etc/restic/r2.env
   # Edit /etc/restic/r2.env, then:
   sudo bash -c 'set -a; source /etc/restic/r2.env; set +a; restic init'
   sudo systemctl daemon-reload && sudo systemctl enable --now tars-backup.timer
   ```

## Workflow

Edit locally → `make validate` → commit & push (`feat/v2-foundation`) → `git pull` on `tars:~/homeserver` → `make up-<stack>`.

# Homeserver (`tars`)

Single-node Docker Compose homeserver on **Ubuntu Server 26.04.1 LTS** behind double NAT.

- **Public (`*.kugelblitz.cc`):** **Cloudflare Tunnel** (`cloudflared`) → **Traefik v3** (`web:80`) → **Authelia** (ForwardAuth / OIDC).
- **Internal (`*.int.kugelblitz.cc`):** LAN-only on **`192.168.1.67:443`** (`websecure`), Let's Encrypt production DNS-01 wildcard cert, **no auth**.
- **Backups:** weekly encrypted **`restic`** → **Cloudflare R2** (`tars-backups`).
- **Monitoring & alerts:** Prometheus + Grafana + cAdvisor + exporters + bare-metal `node_exporter`, split between external **`ntfy.sh`** and self-hosted **`ntfy.kugelblitz.cc`**.

## Architecture

```text
Internet ──► Cloudflare Edge (TLS) ──► cloudflared ──► traefik:80  [web]       ──► Public apps (Authelia)
LAN      ──► 192.168.1.67:443      ──────────────────► traefik:443 [websecure] ──► *.int apps (no auth)
LAN      ──► 192.168.1.67:8080     ──────────────────► traefik dashboard
```

- **Networks:** shared bridge `backbone-network` (`172.20.0.0/16`, `traefik` pinned at `172.20.0.250`), plus isolated networks `karakeep-browser`, `karakeep-search` (`internal`), and `monitoring-internal` (`internal`).
- **Security:** `security-headers` enforces HSTS (`forceSTSHeader: true`); tunnel chains use `rate-limit-cf@file` (`Cf-Connecting-Ip`); `ufw` allows `22`, `443`, `8080` from `192.168.1.0/24` and `172.20.0.1:9100` from `172.20.0.0/16`.
- **SSD-friendly defaults:** stdout `INFO` logs (`json-file` `10m × 3`), `journald` `150M`, Redis AOF off (`save 3600 1`), `MEILI_NO_ANALYTICS=true`, `smartd` 24h poll, `sysstat` & collector timers off, Prometheus `15d`/`2GB` + WAL compression (30s scrape).

> **Routing rule:** Public routers use `entrypoints: web` **only** (Cloudflare terminates TLS — never add `websecure` or redirect `web → websecure`). Internal routers use `entrypoints: websecure` **only** with `lan-chain@file` (bypassed in Authelia).

## Stacks

| Stack | Services (Pinned Tags) | Route / Auth | Persistent Data | Backed Up |
| --- | --- | --- | --- | --- |
| `ingress` | `cloudflared:2026.12.2`, `traefik:v3.8.3`, `whoami:v1.12.0` | `traefik.int.kugelblitz.cc`, `192.168.1.67:8080`, `whoami.kugelblitz.cc` | `/srv/data/traefik/certs/acme.json` | Yes |
| `dbs` | `postgres:18.7-trixie`, `redis:8.8.6-alpine` | `backbone-network` only | `/srv/data/postgres`, vol `redis_data` | `pg_dumpall.sql.gz` |
| `auth` | `authelia:4.39.28` | `auth.kugelblitz.cc` (Postgres + Redis) | `/srv/data/authelia` (config, users, `secrets/`) | Yes |
| `karakeep` | `karakeep:0.36.0`, `karakeep-chrome:release`, `meilisearch:v1.60.2` | `karakeep.kugelblitz.cc` (OIDC + R2 + Gemini `3.1-flash-lite`) | `/srv/data/karakeep/db.db`, vol `meilisearch_data` | `db.db` |
| `monitoring` | `prometheus:v3.17.0`, `grafana:13.4.1`, `cadvisor:v0.62.0`, `postgres-exporter:v0.21.1`, `redis-exporter:v1.101.1` | `prometheus.int.kugelblitz.cc` (LAN), `grafana.kugelblitz.cc` (Authelia SSO) | `/srv/data/grafana/grafana.db`, vol `prometheus_data` | `grafana.db` (dashboards in Git) |
| `ntfy` | `ntfy:v2.41.0` | `ntfy.kugelblitz.cc` (`deny-all` auth, WebSocket/SSE) | `/srv/data/ntfy/user.db` | `user.db` |

## Notifications

| Channel | Failure Domain | Events |
| --- | --- | --- |
| **External `ntfy.sh`** (`/usr/local/bin/notify-ntfy`) | Independent of `tars` | `smartd` SSD alerts, `restic` backup failures, Grafana `critical`/`warning` (`Target Down`, `Disk Usage Warning/Critical`, `High Memory Usage`, `High CPU Temperature`, `Cloudflared HA Degraded`, `Sustained High CPU`, `Container OOM Killed`) |
| **Self-hosted `ntfy.kugelblitz.cc`** (`/usr/local/bin/notify-local` or `http://ntfy:8080`) | Local / routine | `tars-alerts` (`fail2ban` bans), `tars-events` (Grafana `info` `Container Started or Restarted`, daily `reboot-required`, weekly digest, `restic` backup successes), `tars-apps` |

## Repository Layout

```text
homeserver/
├── .env.example          # Shared defaults (TZ, PUID/PGID, ROOT_FQDN, PRIVATE_FQDN, DATA_DIR)
├── Makefile              # init-data, validate, up-*, down-*, restart-*, logs-*, pull-all, ps, pg-dump
├── scripts/backup/       # Weekly restic -> R2 script, r2.env.example, systemd service & timer
└── stacks/
    ├── ingress/          # cloudflared, traefik (+ dynamic/middlewares.yaml), whoami
    ├── dbs/              # postgres (+ postgres/init/), redis
    ├── auth/             # authelia (+ config/*.example)
    ├── karakeep/         # karakeep, chrome, meilisearch
    ├── monitoring/       # prometheus, grafana (dashboards/ & provisioning/), cadvisor, exporters
    └── ntfy/             # ntfy (+ server.yml)
```

## Backups (`scripts/backup/`)

`tars-backup.timer` runs weekly (**Sun `03:30 UTC`**, `Persistent=true`, `IOSchedulingClass=idle`, retention `8 weekly / 6 monthly`) using `/etc/restic/r2.env` (`chmod 600`).

- **Included:** `pg_dumpall.sql.gz`, online SQLite snapshots (`karakeep.db`, `grafana.db`, `ntfy-user.db`), `/srv/data/authelia/`, `/srv/data/traefik/certs/acme.json`, and all `.env` files.
- **Excluded:** raw `/srv/data/postgres`, `grafana/plugins`, `queue.db`, `cache.db`, Redis, Meilisearch, Prometheus TSDB, Karakeep assets (stored directly in R2).
- Keep **`RESTIC_PASSWORD`** in your password manager — snapshots cannot be decrypted without it.

```bash
sudo /usr/local/sbin/tars-backup.sh
sudo bash -c 'set -a; source /etc/restic/r2.env; set +a; restic snapshots'
```

## Fresh Setup

1. **Create dirs & `.env` files** (never commit `.env` or secrets):
   ```bash
   cd ~/homeserver && cp .env.example .env && make init-data
   for s in ingress dbs auth karakeep monitoring ntfy; do
     cp "stacks/$s/.env.example" "stacks/$s/.env" && chmod 600 "stacks/$s/.env"
   done
   ```
2. **Bootstrap Authelia** under `/srv/data/authelia/` from `stacks/auth/config/*.example` (match `postgres_password`/`redis_password` to `stacks/dbs/.env`, generate `oidc_jwks.pem`, random secrets, argon2 user hash, Karakeep PBKDF2 hash, `chmod 600`).
3. **Validate & start:** `make validate && make up-all && make ps`.
4. **Routing & TLS:** point `*.kugelblitz.cc` CNAME → Tunnel `tars` (proxied, **Always Use HTTPS** ON) to `HTTP` → `traefik:80`; point `*.int.kugelblitz.cc` → `192.168.1.67` (DNS-only/local DNS). ACME defaults to **staging** — once DNS-01 passes, truncate `acme.json`, switch `ACME_CA_SERVER` to prod, and run `make up-ingress`.
5. **Install backup timer:**
   ```bash
   sudo install -m 0750 scripts/backup/backup.sh /usr/local/sbin/tars-backup.sh
   sudo install -m 0644 scripts/backup/tars-backup.service scripts/backup/tars-backup.timer /etc/systemd/system/
   sudo mkdir -p /etc/restic && sudo chmod 700 /etc/restic
   sudo install -m 0600 scripts/backup/r2.env.example /etc/restic/r2.env
   # Populate /etc/restic/r2.env, then:
   sudo bash -c 'set -a; source /etc/restic/r2.env; set +a; restic init'
   sudo systemctl daemon-reload && sudo systemctl enable --now tars-backup.timer
   ```

## Workflow

Edit locally → `make validate` → commit & push (`feat/v2-foundation`) → `git pull` on `tars:~/homeserver` → `make up-<stack>`.

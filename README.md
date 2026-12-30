# Homeserver (`tars`)

Single-node Docker Compose homeserver behind double NAT, exposed selectively via **Cloudflare Tunnel**, routed through **Traefik v3**, secured with **Authelia** (ForwardAuth + OIDC), and designed for **Cloudflare R2** free-tier backups.

## Architecture

```text
Internet ──► Cloudflare Edge (TLS) ──► cloudflared ──► traefik:80 ──► Authelia / Apps
                                                         ▲
                                     (optional LAN HTTPS :443, ACME DNS-01 staging -> prod)
```

| Stack | Containers | Persistent Data | Back Up to R2? |
| --- | --- | --- | --- |
| `ingress` | `cloudflared`, `traefik` | `/srv/data/traefik/certs/acme.json` | Optional (re-issuable) |
| `dbs` | `postgres` (18.7), `redis` (8.8.6) | `/srv/data/postgres`, named vol `redis_data` | **Yes** (`pg_dumpall`); skip Redis |
| `auth` | `authelia` (4.39.28) | `/srv/data/authelia` (config, users, secrets) | **Yes** |
| `karakeep` | `karakeep` (0.36.0), `karakeep-chrome`, `meilisearch` (v1.60.2) | `/srv/data/karakeep`, named vol `meilisearch_data` | **Yes** (`db.db`); skip Meilisearch |
| `monitoring` | `prometheus` (v3.17.0), `grafana` (13.4.1), `cadvisor` (v0.62.0), `postgres-exporter` (v0.21.1), `redis-exporter` (v1.101.1) | `/srv/data/grafana`, named vol `prometheus_data` | **Yes** (Grafana); skip Prometheus TSDB |
| `ntfy` | `ntfy` (v2.41.0) | `/srv/data/ntfy` (`user.db`, cache, attachments) | **Yes** (`user.db`) |

- **Zero host ports published** by default (`ufw` stays locked to LAN SSH only).
- **SSD-friendly defaults:** stdout `INFO` logs (Docker daemon caps at `10m × 3`), no Traefik/Postgres log files, Redis AOF disabled (`save 3600 1`), `MEILI_NO_ANALYTICS=true`.
- **Staging ACME by default:** `ACME_CA_SERVER` defaults to Let's Encrypt **staging** in `stacks/ingress/.env.example` so DNS-01 testing never hits production rate limits.

## Quick Start on `tars`

1. **Pull branch & create host directories:**
   ```bash
   cd ~/homeserver
   git fetch origin && git checkout feat/v2-foundation
   cp .env.example .env
   make init-data
   ```

2. **Populate stack `.env` files** (never committed to Git):
   ```bash
   cp stacks/ingress/.env.example stacks/ingress/.env
   cp stacks/dbs/.env.example stacks/dbs/.env
   cp stacks/auth/.env.example stacks/auth/.env
   cp stacks/karakeep/.env.example stacks/karakeep/.env
   ```

3. **Generate Authelia config & secrets under `/srv/data/authelia/`:**
   ```bash
   cp stacks/auth/config/configuration.yml.example /srv/data/authelia/configuration.yml
   cp stacks/auth/config/users_database.yml.example /srv/data/authelia/users_database.yml

   # Generate random secrets (set postgres_password & redis_password to match stacks/dbs/.env!)
   openssl rand -hex 32 > /srv/data/authelia/secrets/jwt_secret
   openssl rand -hex 32 > /srv/data/authelia/secrets/session_secret
   openssl rand -hex 32 > /srv/data/authelia/secrets/storage_encryption_key
   openssl rand -hex 32 > /srv/data/authelia/secrets/oidc_hmac_secret
   openssl genrsa -out /srv/data/authelia/secrets/oidc_jwks.pem 4096

   # Hash Karakeep OIDC secret (put plaintext in stacks/karakeep/.env as OAUTH_CLIENT_SECRET)
   docker run --rm authelia/authelia:4.39.28 authelia crypto hash generate pbkdf2 --variant sha512 --random
   # Hash user password for /srv/data/authelia/users_database.yml
   docker run --rm authelia/authelia:4.39.28 authelia crypto hash generate argon2

   chmod 600 /srv/data/authelia/secrets/* /srv/data/authelia/configuration.yml /srv/data/authelia/users_database.yml
   ```

4. **Validate & start:**
   ```bash
   make validate
   make up-all
   make ps
   ```

5. **Cloudflare Tunnel routing** (Zero Trust → Networks → Tunnels → Public Hostnames):
   - Route `*.kugelblitz.cc` (or individual hostnames: `auth`, `traefik`, `karakeep`) → `HTTP` → `traefik:80`
   - Enable **Always Use HTTPS** in Cloudflare SSL/TLS settings.

6. **Switching Traefik ACME from Staging to Production:**
   Once DNS-01 succeeds with `CF_DNS_API_TOKEN` (scoped `Zone:DNS:Edit` + `Zone:Zone:Read`):
   - Clear `/srv/data/traefik/certs/acme.json` (truncate to empty, keep `chmod 600`)
   - Set `ACME_CA_SERVER=https://acme-v02.api.letsencrypt.org/directory` in `stacks/ingress/.env`
   - Run `make up-ingress`

## Karakeep + Cloudflare R2 Asset Store (Optional)
Uncomment the `ASSET_STORE_S3_*` variables in `stacks/karakeep/.env` to store archived PDFs/screenshots directly in an R2 bucket instead of `/srv/data/karakeep`.

## Workflow
Edit on your local Mac → `make validate` → commit & push → `git pull` on `tars` → `make up-<stack>`.

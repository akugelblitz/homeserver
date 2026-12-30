#!/bin/bash
set -euo pipefail

# Runs automatically ONLY on initial empty PostgreSQL data directory boot.
# To add a new app database later, create the role/db via psql or re-run the helper safely.

create_db_and_user() {
  local db="$1"
  local user="$2"
  local password="$3"

  if [ -z "$password" ]; then
    echo "ERROR: password for database '$db' (user '$user') is empty" >&2
    exit 1
  fi

  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    DO \$\$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${user}') THEN
        EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', '${user}', '${password}');
      END IF;
    END
    \$\$;

    SELECT format('CREATE DATABASE %I OWNER %I', '${db}', '${user}')
    WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${db}')\gexec
EOSQL

  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$db" <<-EOSQL
    GRANT ALL ON SCHEMA public TO "${user}";
EOSQL
}

create_db_and_user "${AUTHELIA_DB_NAME:-authelia}" "${AUTHELIA_DB_USER:-authelia}" "${AUTHELIA_DB_PASSWORD}"

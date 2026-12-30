.PHONY: help init-data validate up-core up-all down-all pull-all ps pg-dump up-% down-% restart-% logs-%

SHELL := /bin/bash
ROOT_DIR := $(CURDIR)

CORE_STACKS := ingress dbs auth
APP_STACKS  := karakeep monitoring ntfy
ALL_STACKS  := $(CORE_STACKS) $(APP_STACKS)

# Root env file (falls back to .env.example during dry validation)
ROOT_ENV := $(if $(wildcard $(ROOT_DIR)/.env),$(ROOT_DIR)/.env,$(ROOT_DIR)/.env.example)

# Helper: run docker compose inside stack dir with root + stack env files
define compose_cmd
	stack_env="$(ROOT_DIR)/stacks/$(1)/.env"; \
	if [ ! -f "$$stack_env" ]; then stack_env="$(ROOT_DIR)/stacks/$(1)/.env.example"; fi; \
	docker compose \
		--project-directory "$(ROOT_DIR)/stacks/$(1)" \
		-f "$(ROOT_DIR)/stacks/$(1)/compose.yaml" \
		--env-file "$(ROOT_ENV)" \
		--env-file "$$stack_env" \
		$(2)
endef

help:
	@echo "Homeserver Stack Management"
	@echo ""
	@echo "  make init-data        Create host data directories under DATA_DIR (/srv/data)"
	@echo "  make validate         Validate all Compose files (uses .env.example if .env absent)"
	@echo "  make up-core          Start core stacks ($(CORE_STACKS))"
	@echo "  make up-all           Start all stacks ($(ALL_STACKS))"
	@echo "  make up-<stack>       Start a single stack (e.g. make up-karakeep)"
	@echo "  make down-all         Stop all stacks (reverse order)"
	@echo "  make down-<stack>     Stop a single stack"
	@echo "  make restart-<stack>  Restart a single stack"
	@echo "  make logs-<stack>     Tail logs for a single stack"
	@echo "  make pull-all         Pull latest pinned images for all stacks"
	@echo "  make ps               List running containers"
	@echo "  make pg-dump          Dump centralized Postgres to stdout/file for backup testing"

init-data:
	@set -a; source "$(ROOT_ENV)"; set +a; \
	dir="$${DATA_DIR:-/srv/data}"; \
	echo "Creating data directories under $$dir..."; \
	sudo mkdir -p "$$dir/traefik/certs" "$$dir/postgres" "$$dir/authelia/secrets" "$$dir/karakeep" "$$dir/grafana" "$$dir/ntfy/attachments"; \
	sudo touch "$$dir/traefik/certs/acme.json"; \
	sudo chmod 600 "$$dir/traefik/certs/acme.json"; \
	sudo chown -R "$${PUID:-1000}:$${PGID:-1000}" "$$dir/authelia" "$$dir/karakeep" "$$dir/grafana" "$$dir/ntfy"; \
	sudo chmod 700 "$$dir/authelia/secrets"; \
	echo "Done."

validate:
	@echo "=== Validating Compose stacks ==="
	@for stack in $(ALL_STACKS); do \
		echo "  -> $$stack"; \
		$(call compose_cmd,$$stack,config --quiet); \
	done
	@echo "All Compose stacks are valid."

up-core:
	@for stack in $(CORE_STACKS); do \
		echo "=== Starting $$stack ==="; \
		$(call compose_cmd,$$stack,up -d); \
	done

up-all: up-core
	@for stack in $(APP_STACKS); do \
		echo "=== Starting $$stack ==="; \
		$(call compose_cmd,$$stack,up -d); \
	done

up-%:
	@$(call compose_cmd,$*,up -d)

down-all:
	@for stack in $$(echo "$(ALL_STACKS)" | awk '{for(i=NF;i>=1;i--) printf "%s ", $$i}'); do \
		echo "=== Stopping $$stack ==="; \
		$(call compose_cmd,$$stack,down); \
	done

down-%:
	@$(call compose_cmd,$*,down)

restart-%:
	@$(call compose_cmd,$*,restart)

logs-%:
	@$(call compose_cmd,$*,logs -f --tail=100)

pull-all:
	@for stack in $(ALL_STACKS); do \
		echo "=== Pulling $$stack ==="; \
		$(call compose_cmd,$$stack,pull); \
	done

ps:
	@docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"

pg-dump:
	@set -a; source "$(ROOT_ENV)"; set +a; \
	out="pg_dump_$$(date -u +%Y%m%dT%H%M%SZ).sql.gz"; \
	docker exec postgres pg_dumpall -U "$${POSTGRES_USER:-postgres}" | gzip > "$$out"; \
	echo "Wrote $$out"

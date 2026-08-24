DC := docker compose
FRFIX_DIR := $(CURDIR)/../frfix

.PHONY: up down restart ps logs rollout build pull clean mdns-install mdns-status backup backup-install backup-status frfix-install frfix-status frfix-logs frfix-restart

up:            ## Start proxy + all apps
	$(DC) up -d

down:          ## Stop everything
	$(DC) down

restart:       ## Restart everything
	$(DC) restart

ps:            ## Show status
	$(DC) ps

logs:          ## Tail logs. app=<name> for one app, else all
	$(DC) logs -f $(app)

rollout:       ## Rebuild + restart one app: make rollout app=ouioui
	@test -n "$(app)" || (echo "usage: make rollout app=<name>"; exit 1)
	$(DC) up -d --build --force-recreate $(app)

build:         ## Rebuild image(s) without starting. app=<name> optional
	$(DC) build $(app)

clean:         ## Stop and remove volumes (DESTROYS app data)
	$(DC) down -v

mdns-install:  ## Publish *.local names on the LAN at boot (needs sudo, once)
	sudo cp scripts/homelab-mdns.service /etc/systemd/system/homelab-mdns.service
	sudo systemctl daemon-reload
	sudo systemctl enable --now homelab-mdns.service

mdns-status:   ## Show the mDNS alias service state
	systemctl status homelab-mdns.service --no-pager

backup:        ## Back up all app data now (stops each app for a few seconds)
	sudo scripts/backup.sh

backup-install: ## Install the weekly backup timer (needs sudo, once)
	sudo cp scripts/homelab-backup.service /etc/systemd/system/homelab-backup.service
	sudo cp scripts/homelab-backup.timer /etc/systemd/system/homelab-backup.timer
	sudo systemctl daemon-reload
	sudo systemctl enable --now homelab-backup.timer

backup-status: ## Show next backup run and the last result
	@systemctl list-timers homelab-backup.timer --no-pager
	@systemctl status homelab-backup.service --no-pager || true

frfix-install: ## Install the frfix French autocorrect daemon (once, per machine)
	@test -x "$(FRFIX_DIR)/setup.sh" || (echo "frfix checkout not found at $(FRFIX_DIR)"; exit 1)
	"$(FRFIX_DIR)/setup.sh"
	systemctl --user enable --now frfix

frfix-status:  ## Show the frfix daemon state
	@systemctl --user status frfix --no-pager || true

frfix-logs:    ## Tail the frfix daemon log
	journalctl --user -u frfix -f

frfix-restart: ## Restart the frfix daemon (after editing its config)
	systemctl --user restart frfix

help:
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | sed 's/:.*##/\t/'

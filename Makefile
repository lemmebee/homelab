DC := docker compose

.PHONY: up down restart ps logs rollout build pull clean mdns-install mdns-status dns-ip dns-test backup backup-install backup-status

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

dns-ip:        ## Print the DNS_BIND_IP line to put in .env (this host's LAN IP)
	@echo "DNS_BIND_IP=$$(ip -4 -o route get 1.1.1.1 | awk '{print $$7}')"

dns-test:      ## Check AdGuard answers and filters. host=<name> to test one name
	@ip=$$(grep -E '^DNS_BIND_IP=' .env | cut -d= -f2); \
	echo "resolving via $$ip"; \
	dig +short @$$ip $(or $(host),example.com); \
	echo "blocked sample (expect 0.0.0.0 or empty):"; \
	dig +short @$$ip doubleclick.net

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

help:
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | sed 's/:.*##/\t/'

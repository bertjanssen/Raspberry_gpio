# Installs gpiorelay.sh system wide. Run with sudo:
#   sudo make install
#   sudo make install-service   (also switch all relays off at boot)
#   sudo make uninstall
#   make test                   (no hardware needed)
#   make lint                   (needs shellcheck)

PREFIX ?= /usr/local
BINDIR  = $(PREFIX)/bin
CONFDIR = /etc
UNITDIR = /etc/systemd/system

.PHONY: install install-service uninstall test lint

install:
	install -m 0755 gpiorelay.sh $(BINDIR)/gpiorelay.sh
	@if [ ! -f $(CONFDIR)/gpiorelay.conf ]; then \
		install -m 0644 gpiorelay.conf.example $(CONFDIR)/gpiorelay.conf; \
		echo "installed default config to $(CONFDIR)/gpiorelay.conf"; \
	else \
		echo "keeping existing $(CONFDIR)/gpiorelay.conf"; \
	fi
	@echo "installed $(BINDIR)/gpiorelay.sh"

install-service: install
	install -m 0644 systemd/gpiorelay-init.service $(UNITDIR)/gpiorelay-init.service
	systemctl daemon-reload
	systemctl enable --now gpiorelay-init.service
	@echo "enabled gpiorelay-init.service"

uninstall:
	-systemctl disable --now gpiorelay-init.service 2>/dev/null
	rm -f $(UNITDIR)/gpiorelay-init.service $(BINDIR)/gpiorelay.sh
	-systemctl daemon-reload 2>/dev/null
	@echo "removed gpiorelay.sh ($(CONFDIR)/gpiorelay.conf was left in place)"

test:
	bash tests/run_tests.sh

lint:
	shellcheck -s bash gpiorelay.sh tests/run_tests.sh

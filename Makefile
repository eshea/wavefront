ARCHETYPE ?= python-web
APP_PORT ?= 8002
HEALTH_PATH ?= /healthz
PYTHON ?= python3
VENV ?= .venv
PY := $(VENV)/bin/python
PIP := $(VENV)/bin/pip
PORT ?= 5055
HOST ?= 127.0.0.1
FLASK_DEBUG ?= 1
START_FLASK_DEBUG ?= 0
TMPDIR ?= /tmp
SERVER_DIR := $(TMPDIR)/wavefront
SERVER_PID := $(SERVER_DIR)/server.pid
SERVER_LOG := $(SERVER_DIR)/server.log

.PHONY: ci build test lint deploy health logs run start stop restart status server-logs install migrate conformance

ci:
	$(MAKE) install
	$(MAKE) lint
	$(MAKE) test
	$(MAKE) build

install:
	$(PYTHON) -m venv $(VENV)
	$(VENV)/bin/python -m pip install --disable-pip-version-check --only-binary=:all: --require-hashes -r requirements-ci.lock

build:
	$(PY) -m compileall app.py engine tests

test:
	$(PY) -m unittest tests.test_app

lint:
	$(PY) -m compileall app.py engine tests

run:
	HOST=$(HOST) PORT=$(PORT) FLASK_DEBUG=$(FLASK_DEBUG) $(PY) app.py

start:
	@mkdir -p $(SERVER_DIR)
	@if [ -f $(SERVER_PID) ] && kill -0 "$$(cat $(SERVER_PID))" >/dev/null 2>&1; then \
		echo "[start] already running: $$(cat $(SERVER_PID))"; \
		exit 0; \
	fi
	@$(PY) -c 'import os, pathlib, subprocess, sys; d = pathlib.Path(r"$(SERVER_DIR)"); d.mkdir(parents=True, exist_ok=True); env = os.environ.copy(); env.update({"HOST": "$(HOST)", "PORT": "$(PORT)", "FLASK_DEBUG": "$(START_FLASK_DEBUG)"}); log = open(r"$(SERVER_LOG)", "ab"); proc = subprocess.Popen([sys.executable, "app.py"], cwd=r"$(CURDIR)", env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, start_new_session=True); pathlib.Path(r"$(SERVER_PID)").write_text(str(proc.pid)); print(f"[start] pid={proc.pid} log=$(SERVER_LOG)")'

stop:
	@if [ -f $(SERVER_PID) ]; then \
		pid="$$(cat $(SERVER_PID))"; \
		if kill -0 "$$pid" >/dev/null 2>&1; then \
			kill "$$pid"; \
			echo "[stop] sent SIGTERM to $$pid"; \
		else \
			echo "[stop] stale pidfile $$pid"; \
		fi; \
		rm -f $(SERVER_PID); \
	else \
		echo "[stop] no pidfile at $(SERVER_PID)"; \
	fi

restart: stop start

status:
	@if [ -f $(SERVER_PID) ] && kill -0 "$$(cat $(SERVER_PID))" >/dev/null 2>&1; then \
		echo "[status] running pid=$$(cat $(SERVER_PID))"; \
	else \
		echo "[status] not running"; \
	fi

server-logs:
	tail -f $(SERVER_LOG)

deploy: ## Prepare the exact commit outside the running tree.
	@test -n "$(DEPLOY_SHA)" || { echo "Use ci/deploy-sha.sh with a qualified commit" >&2; exit 1; }
	$(MAKE) install
	$(MAKE) build
	$(MAKE) migrate
	$(MAKE) activate

.PHONY: activate
activate: ## PM2 cutover and checks for a prepared release. No migrations.
	python3 -ISB ci/activate-pm2.py wavefront
	$(MAKE) health
	python3 -ISB ci/activate-pm2.py --verify wavefront
	if [ "$(ARMITAGE_DEFER_SAVE)" != 1 ]; then python3 -ISB ci/activate-pm2.py --save wavefront; fi

migrate:
	@echo "no migrations"

health: ## Require application readiness and the requested revision.
	@HEALTH_RETRIES=30 HEALTH_INTERVAL=1 HEALTH_SERVICE=wavefront \
	  HEALTH_EXPECT='{"ok":true}' ./ci/health-check.sh "http://127.0.0.1:$(APP_PORT)$(HEALTH_PATH)"

logs:
	pm2 logs wavefront --lines 100

conformance: ## Verify the vendored structural Makefile contract.
	@./ci/conformance-check.sh --archetype "$(ARCHETYPE)" .

.PHONY: setup agent-sdk

# Everything a fresh clone needs: the viewer's node modules, the Python helpers,
# Elixir deps, the database, the asset toolchain and Claude's Agent SDK sidecar.
setup: ## Install dependencies and create the database.
	npm ci --prefix assets --ignore-scripts --no-audit --no-fund --loglevel=error
	uv sync --project py --quiet
	mix setup

# Claude's Agent SDK sidecar (priv/agent/claude_sdk, Clay.Agent.Claude), at the
# version its lockfile pins, without the SDK's bundled claude binaries.
agent-sdk:
	npm ci --prefix priv/agent/claude_sdk --ignore-scripts --no-audit --no-fund --loglevel=error

.PHONY: viewer-unit plugin-tests nav-check viewer-check

# The plugin tests that gate a merge, from mix test.full / CI. Add a plugin's dir here to gate it.
plugin-tests: ## Run the gated plugins' pytest dirs.
	uv run --project py pytest -n auto --dist loadgroup plugins/print_extras/tests plugins/mirror/tests plugins/flatten_bottom/tests plugins/fit_bed/tests plugins/texture/tests plugins/curve_split/tests

# The viewer's node tests: nav_input.js's pure functions, and the navigation engine on a
# few DOM stubs. Recorded traces replay in nav-check's trace-replay scenarios.
viewer-unit: ## Run the viewer's node --test files.
	node --test 'assets/viewer-test/*.test.mjs'

# Camera navigation on one device (assets/viewer-test/nav-check.js): builds the test
# bundle, serves it on a free port, runs nav-check in a named playwright-cli session and
# writes $(OUT)/$(DEVICE)-$(BROWSER).jsonl, then closes the session and stops the server
# (browser-run.sh). It fails when the run fails or writes no scenarios. NAV_DIR points it
# at another tree's viewer-test, such as an archive of main for the baseline. NAV_PORT
# and NAV_SESSION override the free port and the session name. The default name is short
# (nav-check-dc, -pw, -sw...) because macOS caps the session's socket path at 104 bytes.
BROWSER ?= chromium
DEVICE ?= desktop
OUT ?= tmp/nav-check
NAV_DIR ?= assets/viewer-test
SHELL_URL ?=
export SHELL_URL
nav-check: ## Measure camera navigation. Usage: make nav-check BROWSER=chromium|webkit|firefox DEVICE=desktop|phone|phone-shell OUT=<dir>
	@set -eu; \
	case "$(DEVICE)-$(BROWSER)" in \
		desktop-chromium|desktop-webkit|desktop-firefox) config=desktop-$(BROWSER).json; query= ;; \
		phone-webkit) config=iphone-webkit.json; query= ;; \
		phone-shell-webkit) config=iphone-webkit.json; \
			[ -n "$$SHELL_URL" ] || { echo 'phone-shell requires SHELL_URL pointing to one of your projects'; exit 2; }; \
			query=$$(python3 -c 'import os, urllib.parse; print("?device=shell&shellUrl=" + urllib.parse.quote(os.environ["SHELL_URL"], safe=""))') ;; \
		*) echo "DEVICE=desktop takes BROWSER=chromium, webkit or firefox; phone and phone-shell take webkit"; exit 2 ;; \
	esac; \
	dir=$$(cd "$(NAV_DIR)" && pwd); \
	mkdir -p "$(OUT)"; out=$$(cd "$(OUT)" && pwd)/$(DEVICE)-$(BROWSER).jsonl; \
	"$$dir/build.sh"; \
	session=$(NAV_SESSION); [ -n "$$session" ] || session=nav-check-$$(echo "$(DEVICE)" | sed 's/phone-shell/s/; s/^\(.\).*/\1/')$$(echo "$(BROWSER)" | cut -c1); \
	res=$$(NAV_PORT=$(NAV_PORT) assets/viewer-test/browser-run.sh "$$dir" "$$dir/nav-check.js" $$config $$session "$$query"); \
	printf '%s\n' "$$res" | jq -r . > "$$out"; \
	n=$$(grep -c . "$$out" || true); echo "$$n scenarios in $$out"; \
	[ "$$n" -gt 0 ]

# One of the viewer's browser checks, assets/viewer-test/$(CHECK)-check.js, served and run
# the same way. DEVICE=phone is iPhone WebKit, desktop is Chromium. It prints the check's
# PASS and FAIL lines and fails on a FAIL, and also when fewer checks pass than the
# script's header says it makes ("// N checks"), so a check that quietly stopped running
# fails too. The session is vc-<initials><device>: vc-csdd is curve-split-drag on desktop.
# print-flow needs a printable project named c4_print_evidence in your workspace.
# Both devices use PRINT_URL (a complete Print route), or PORT for that project:
# make viewer-check CHECK=print-flow DEVICE=desktop PORT=4825 (repeat DEVICE=phone)
# PRINT_URL='http://localhost:4825/p/c4_print_evidence?tab=print' overrides PORT.
PRINT_URL ?= http://localhost:$(if $(PORT),$(PORT),4747)/p/c4_print_evidence?tab=print
# multicam-dock needs ROUND_URL: a project page with a completed comparison it can take.
ROUND_URL ?=
# first-message needs APP_URL: a scratch Clay server with stub agent CLIs. It makes projects there.
APP_URL ?=
CHECK ?=
viewer-check: ## Run one viewer check. Usage: make viewer-check CHECK=areas|touch|coloring|plates|selection|stage-motion|curve-split|curve-split-drag|print-flow|multicam|multicam-dock|first-message DEVICE=phone|desktop
	@set -eu; \
	dir=$$(cd assets/viewer-test && pwd); script=$$dir/$(CHECK)-check.js; \
	[ -f "$$script" ] || { echo "CHECK=$(CHECK): there is no $$script"; exit 2; }; \
	case "$(DEVICE)" in phone) config=iphone-webkit.json ;; desktop) config=desktop-chromium.json ;; *) echo "DEVICE takes phone or desktop"; exit 2 ;; esac; \
	want=$$(sed -n 's|^// \([0-9][0-9]*\) checks.*|\1|p' "$$script" | head -1); \
	[ -n "$$want" ] || { echo "$$script has no '// N checks' line"; exit 2; }; \
	"$$dir/build.sh"; \
	session=$(NAV_SESSION); [ -n "$$session" ] || session=vc-$$(echo "$(CHECK)" | sed 's/\([a-z]\)[a-z]*/\1/g; s/-//g')$$(echo "$(DEVICE)" | cut -c1); \
	query=; \
	if [ "$(CHECK)" = draft-framing ]; then query='?mode=none'; fi; \
	if [ "$(CHECK)" = print-flow ]; then query=$$(printf '%s' '$(PRINT_URL)' | python3 -c 'import sys, urllib.parse; print("?printUrl=" + urllib.parse.quote(sys.stdin.read(), safe=""))'); fi; \
	if [ "$(CHECK)" = multicam-dock ]; then \
	  [ -n '$(ROUND_URL)' ] || { echo "CHECK=multicam-dock needs ROUND_URL, a project page with a completed comparison"; exit 2; }; \
	  query=$$(printf '%s' '$(ROUND_URL)' | python3 -c 'import sys, urllib.parse; print("?roundUrl=" + urllib.parse.quote(sys.stdin.read(), safe=""))'); fi; \
	if [ "$(CHECK)" = first-message ]; then \
	  [ -n '$(APP_URL)' ] || { echo "CHECK=first-message needs APP_URL, a scratch Clay server"; exit 2; }; \
	  query=$$(printf '%s' '$(APP_URL)' | python3 -c 'import sys, urllib.parse; print("?appUrl=" + urllib.parse.quote(sys.stdin.read(), safe=""))'); fi; \
	res=$$(NAV_PORT=$(NAV_PORT) "$$dir/browser-run.sh" "$$dir" "$$script" $$config $$session "$$query"); \
	lines=$$(printf '%s\n' "$$res" | jq -r 'if type == "array" then .[] | "\(if .ok then "PASS" else "FAIL" end)  \(.name)" else . end'); \
	printf '%s\n' "$$lines"; \
	pass=$$(printf '%s\n' "$$lines" | grep -c '^PASS' || true); fail=$$(printf '%s\n' "$$lines" | grep -c '^FAIL' || true); \
	echo "$(CHECK) on $(DEVICE): $$pass PASS, $$fail FAIL, $$want expected"; \
	[ "$$fail" -eq 0 ] && [ "$$pass" -ge "$$want" ]

# Optional, untracked local targets.
-include make/local.mk

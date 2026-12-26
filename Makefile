BLOOD  ?= $(HOME)/.blood/bin/blood
PREFIX ?= $(HOME)/Applications
APP    := $(PREFIX)/TesseraWM.app
AGENT  := $(HOME)/Library/LaunchAgents/dev.tessera.wm.plist

.PHONY: build check test bench app install link run restart autostart autostart-status unautostart clean

build:
	mkdir -p build
	$(BLOOD) build tessera.main --release -o build/tessera
	$(BLOOD) build tessera.settings.main --release -o build/tessera-settings

check:
	$(BLOOD) check

test:
	$(BLOOD) test

bench:
	mkdir -p build
	$(BLOOD) build tessera.bench.main --release -o build/tessera-bench
	./build/tessera-bench

# build/TesseraWM.app, without installing it.
app: build
	sh ./scripts/bundle.sh build

install: build
	mkdir -p "$(PREFIX)"
	sh ./scripts/bundle.sh "$(PREFIX)"

# Put the `tessera` CLI on your PATH (same binary as the app).
BINDIR ?= $(HOME)/.local/bin
link: install
	mkdir -p "$(BINDIR)"
	ln -sf "$(APP)/Contents/MacOS/tessera" "$(BINDIR)/tessera"
	@echo "linked $(BINDIR)/tessera"

run: install
	open "$(APP)"

restart: install
	-pkill -x tessera; sleep 0.3; open "$(APP)"

LOG := $(HOME)/Library/Logs/Tessera.log

# Start Tessera at login, and restart it if it crashes (quitting from the menu keeps it
# quit until next login). If another tiling WM is running, Tessera waits for it to quit.
autostart: install
	mkdir -p "$(dir $(AGENT))"
	printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
	  '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
	  '<plist version="1.0"><dict>' \
	  '<key>Label</key><string>dev.tessera.wm</string>' \
	  '<key>ProgramArguments</key><array><string>$(APP)/Contents/MacOS/tessera</string><string>start</string></array>' \
	  '<key>RunAtLoad</key><true/>' \
	  '<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>' \
	  '<key>ThrottleInterval</key><integer>10</integer>' \
	  '<key>ProcessType</key><string>Interactive</string>' \
	  '<key>StandardErrorPath</key><string>$(LOG)</string>' \
	  '<key>StandardOutPath</key><string>$(LOG)</string>' \
	  '</dict></plist>' > "$(AGENT)"
	plutil -lint "$(AGENT)"
	-launchctl bootout gui/$$(id -u)/dev.tessera.wm 2>/dev/null
	launchctl bootstrap gui/$$(id -u) "$(AGENT)"
	@echo "Tessera now starts at login. Log: $(LOG). Undo with: make unautostart"

autostart-status:
	@launchctl print gui/$$(id -u)/dev.tessera.wm 2>/dev/null | grep -E '^\s*(state|pid|last exit code)' || echo "not set up (run: make autostart)"

unautostart:
	-launchctl bootout gui/$$(id -u)/dev.tessera.wm
	rm -f "$(AGENT)"

clean:
	rm -f build/tessera build/tessera-settings build/tessera-bench

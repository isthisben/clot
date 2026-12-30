SHELL := /bin/sh
CC := xcrun clang
OBJC := -Os -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Wno-c23-extensions -Wno-deprecated-declarations -mmacosx-version-min=15.0
MEDIA := -framework Foundation -framework AVFoundation -framework AppKit -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework ImageIO -framework QuartzCore
NATIVE := $(MEDIA) -framework ApplicationServices -framework Metal -framework ScreenCaptureKit
SRC := $(wildcard src/*.blood src/*.m src/*.h src/*.metal)
.PHONY: all bootstrap release interface app dmg check check-interface test test-interface test-media test-live test-audio test-mic benchmark-audio benchmark-cpu test-clients test-soundtrack benchmark-idle benchmark demo film verify

all: release

bootstrap:
	sh scripts/bootstrap.sh

release: dist/clot
	@if ! test -s dist/SHA256SUMS || ! test -s dist/clot-macos-arm64.tar.gz || ! test -s dist/clot-macos-arm64.tar.gz.sha256; then \
		sh scripts/build-release.sh; \
	fi

dist/clot: $(SRC) scripts/env.sh scripts/build-release.sh scripts/package.py LICENSE $(wildcard licenses/*)
	sh scripts/build-release.sh

interface: dist/clot-ui

dist/clot-ui: $(wildcard interface/*.blood) interface/package.lock scripts/env.sh
	@. ./scripts/env.sh && mkdir -p "$$ROOT/dist" && cd interface && "$$BLOOD" check && "$$BLOOD" lint clot_ui && "$$BLOOD" build --release -o "$$ROOT/dist/clot-ui"

app: dist/clot-ui.app

dmg: dist/clot-ui-macos-arm64.dmg

dist/clot-ui.app: dist/clot dist/clot-ui scripts/package-ui.sh interface/logo.png LICENSE $(wildcard licenses/*)
	sh scripts/package-ui.sh app

dist/clot-ui-macos-arm64.dmg: dist/clot-ui.app scripts/package-ui.sh
	sh scripts/package-ui.sh dmg

check:
	@. ./scripts/env.sh && cd src && "$$BLOOD" check && "$$BLOOD" lint
	$(CC) $(OBJC) -Werror -fsyntax-only src/*.m

check-interface:
	@. ./scripts/env.sh && cd interface && "$$BLOOD" check && "$$BLOOD" lint clot_ui

test-interface:
	@. ./scripts/env.sh && cd interface && "$$BLOOD" test

test: release check .build/motion
	@. ./scripts/env.sh && cd src && BLOOD_NO_VERDICT_CACHE=1 "$$BLOOD" test
	.build/motion
	python3 tests/protocol.py
	python3 tests/receipts.py
	sh tests/install.sh

.build:
	mkdir -p .build

.build/motion: tests/motion.c src/motion.h | .build
	$(CC) -std=c17 -Wall -Wextra -Werror $< -o $@

.build/fixture: tests/fixture.m src/demo.m src/clot.h | .build
	$(CC) $(OBJC) tests/fixture.m src/demo.m $(NATIVE) -o $@

.build/render-test: tests/render.m src/movie.m src/audio.m src/audio.h src/render.m src/demo.m src/targets.m src/clot.h src/composite.metal src/motion.h | .build
	$(CC) $(OBJC) $(filter %.m,$^) $(NATIVE) -o $@

.build/inspect: tests/inspect.m | .build
	$(CC) $(OBJC) $< $(MEDIA) -o $@

.build/play: tests/play.m | .build
	$(CC) $(OBJC) $< $(MEDIA) -o $@

.build/mix-test: tests/mix.m src/audio.m src/audio.h src/clot.h | .build
	$(CC) $(OBJC) $(filter %.m,$^) $(NATIVE) -o $@

test-media: .build/render-test .build/inspect .build/play .build/mix-test
	python3 tests/media.py

test-clients: release | .build
	sh tests/clients.sh

test-soundtrack: release .build/inspect
	python3 tests/soundtrack.py

test-live: release .build/fixture .build/inspect .build/play
	python3 tests/live.py

test-audio test-mic: release .build/fixture .build/inspect .build/play
	python3 tests/audio.py $(if $(filter test-mic,$@),--microphone)

.build/usage.dylib: tests/usage.c | .build
	$(CC) -std=c17 -Wall -Wextra -Werror -dynamiclib $< -o $@

benchmark-audio: benchmark-cpu

benchmark-cpu: release .build/fixture .build/inspect .build/usage.dylib
	python3 tests/benchmark_audio.py

benchmark-idle: release | .build
	python3 tests/idle.py

benchmark: benchmark-idle .build/fixture .build/inspect
	python3 tests/benchmark.py

demo: release .build/inspect
	python3 tests/demo.py

film: release
	sh video/render.sh

verify: .build/inspect .build/play
	python3 tests/verify.py

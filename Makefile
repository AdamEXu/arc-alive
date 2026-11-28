NAME     := ArcKeepAlive
DYLIB    := build/$(NAME).dylib
SRC      := $(wildcard src/*.m)
CFLAGS   := -fobjc-arc -fmodules -O2 -Wall -mmacosx-version-min=13.0 -Ibuild
ARCHS    := -arch arm64 -arch x86_64
LDFLAGS  := -dynamiclib -framework Foundation -framework CFNetwork -framework Security \
            -install_name @executable_path/../Frameworks/$(NAME).dylib
BINCFLAGS := -O2 -Wall -mmacosx-version-min=13.0
TOOLS    := build/inject build/macho-scan build/app-swap
ARC_ALIVE_BUILD_ROOT ?= $(if $(wildcard /Volumes/T9),/Volumes/T9/cache/arc-alive-build,$(HOME)/.cache/arc-alive-build)
UPDATER_RELEASE_TESTING_BUILD_PATH ?= $(ARC_ALIVE_BUILD_ROOT)/updater-release-testing
IMPORTER_RELEASE_BUILD_PATH ?= $(ARC_ALIVE_BUILD_ROOT)/importer-release
GRANT    := build/keychain-grant

all: $(DYLIB) $(GRANT) $(TOOLS)

$(DYLIB): $(SRC) src/ka.h build/config_default.h build/config_history.h build/store_root.h
	@mkdir -p build
	clang $(ARCHS) $(CFLAGS) $(LDFLAGS) -o $@ $(SRC)

$(GRANT): helper/keychain-grant.m
	@mkdir -p build
	clang $(ARCHS) -fobjc-arc $(BINCFLAGS) -framework Foundation -framework Security -o $@ $<

build/inject: tools/inject.c
	@mkdir -p build
	clang $(ARCHS) $(BINCFLAGS) -o $@ $<

build/macho-scan: tools/macho-scan.c
	@mkdir -p build
	clang $(ARCHS) $(BINCFLAGS) -o $@ $<

build/app-swap: tools/app-swap.c
	@mkdir -p build
	clang $(ARCHS) $(BINCFLAGS) -o $@ $<

build/store_root.h: store-root.txt scripts/render-store-root.sh
	./scripts/render-store-root.sh

build/config_default.h: config.default.json
	@mkdir -p build
	{ \
	  echo 'unsigned char config_default_json[] = {'; \
	  od -An -v -tu1 config.default.json | awk '{for (i = 1; i <= NF; i++) printf "%s,", $$i}'; \
	  echo '};'; \
	  printf 'unsigned int config_default_json_len = %s;\n' "$$(wc -c < config.default.json | tr -d ' ')"; \
	} > $@

build/config_history.h: config.history.json
	@mkdir -p build
	{ \
	  echo 'unsigned char config_history_json[] = {'; \
	  od -An -v -tu1 config.history.json | awk '{for (i = 1; i <= NF; i++) printf "%s,", $$i}'; \
	  echo '};'; \
	  printf 'unsigned int config_history_json_len = %s;\n' "$$(wc -c < config.history.json | tr -d ' ')"; \
	} > $@

clean:
	rm -rf build


build/ArcKeepAlive-testing.dylib: $(SRC) src/ka.h build/config_default.h build/config_history.h build/store_root.h
	@mkdir -p build
	clang $(ARCHS) $(CFLAGS) -DKA_UPDATE_GATE_TEST_OVERRIDES=1 $(LDFLAGS) -o $@ $(SRC)

testing-runtime: build/ArcKeepAlive-testing.dylib build/store_root.h
	./scripts/render-store-root.sh
	DEVELOPER_DIR="$${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build -c release --package-path updater --build-path "$(UPDATER_RELEASE_TESTING_BUILD_PATH)" -Xswiftc -DTESTING --product arc-alive-update
	@mkdir -p build/testing
	cp "$$(DEVELOPER_DIR="$${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build -c release --package-path updater --build-path "$(UPDATER_RELEASE_TESTING_BUILD_PATH)" --show-bin-path)/arc-alive-update" build/testing/arc-alive-update
	cp build/ArcKeepAlive-testing.dylib build/testing/ArcKeepAlive.dylib

# arc-alive-import, the browser importer the installer runs. Needs network
# once, to fetch the pinned SQLCipher source.
importer:
	./importer/scripts/build-sqlcipher.sh
	DEVELOPER_DIR="$${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build -c release --package-path importer --build-path "$(IMPORTER_RELEASE_BUILD_PATH)" --product arc-alive-import --arch arm64
	@mkdir -p build/importer
	cp "$$(DEVELOPER_DIR="$${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build -c release --package-path importer --build-path "$(IMPORTER_RELEASE_BUILD_PATH)" --show-bin-path)/arc-alive-import" build/importer/arc-alive-import
	cp importer/third_party/sqlcipher/LICENSE.md build/importer/SQLCipher-LICENSE.md

.PHONY: all clean testing-runtime importer

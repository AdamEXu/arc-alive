NAME     := ArcKeepAlive
DYLIB    := build/$(NAME).dylib
SRC      := $(wildcard src/*.m)
CFLAGS   := -fobjc-arc -fmodules -O2 -Wall -mmacosx-version-min=13.0 -Ibuild
ARCHS    := -arch arm64 -arch x86_64
LDFLAGS  := -dynamiclib -framework Foundation -framework CFNetwork -framework Security \
            -install_name @executable_path/../Frameworks/$(NAME).dylib
BINCFLAGS := -O2 -Wall -mmacosx-version-min=13.0
TOOLS    := build/inject build/macho-scan build/app-swap
GRANT    := build/keychain-grant

all: $(DYLIB) $(GRANT) $(TOOLS)

$(DYLIB): $(SRC) src/ka.h build/config_default.h build/store_root.h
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

clean:
	rm -rf build

.PHONY: all clean

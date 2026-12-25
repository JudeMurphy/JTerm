CC = /usr/bin/clang
FLAGS = -arch arm64 -mcpu=apple-m4 -O3 -flto -fstack-protector-strong -Ivendor/include -Ivendor/src
CORE = Terminal.c vendor/src/*.c ascii.S
HEADERS = *.h vendor/include/*.h vendor/src/*.h
APP = .build/JTerm.app
BIN = $(APP)/Contents/MacOS/JTerm
CHECK = .build/JTermChecks.app
CHECK_BIN = $(CHECK)/Contents/MacOS/JTerm
FRAMEWORKS = -framework Cocoa -framework Metal -framework QuartzCore -framework CoreText
all: $(BIN)

# Keep the signing choice local and rebuild both bundles when it changes.
.signing-identity:
	@test -e $@ || echo - > $@

.build/publish: Tools/Publish.c
	mkdir -p .build
	$(CC) -Wall -O2 $< -o $@

$(BIN): SOURCES = *.m
$(CHECK_BIN): SOURCES = -DM4TERM_TEST Profiles.m Session.m Renderer.m Tests/AppTests.m
$(CHECK_BIN): Tests/AppTests.m

# Link before creating the bundle. macOS can deny ld writes even in a staged MacOS directory.
$(BIN) $(CHECK_BIN): $(CORE) $(HEADERS) *.m *.metal JTerm.sdef Info.plist JTerm.icns vendor/LICENSE Makefile .build/publish .signing-identity
	@set -eu; \
	identity=$$(cat .signing-identity); \
	test -n "$$identity" || { echo "Empty .signing-identity" >&2; exit 1; }; \
	tmp=$$(mktemp -d .build/package.XXXXXX); \
	trap 'rm -rf "$$tmp"' EXIT; \
	$(CC) $(FLAGS) -fobjc-arc -Wall $(CORE) $(SOURCES) $(FRAMEWORKS) -o "$$tmp/linked"; \
	dir="$$tmp/bundle/Contents"; \
	mkdir -p "$$dir/MacOS" "$$dir/Resources"; \
	mv "$$tmp/linked" "$$dir/MacOS/JTerm"; \
	cp Info.plist "$$dir/"; \
	plutil -lint -s "$$dir/Info.plist"; \
	cp *.metal JTerm.sdef JTerm.icns vendor/LICENSE "$$dir/Resources/"; \
	if [ "$@" = "$(CHECK_BIN)" ]; then \
	    plutil -replace CFBundleIdentifier -string local.judemurphy.JTermChecks "$$dir/Info.plist"; \
	    plutil -replace CFBundleName -string JTermChecks "$$dir/Info.plist"; \
	fi; \
	codesign --force --sign "$$identity" "$$tmp/bundle"; \
	mv "$$tmp/bundle" "$$tmp/JTerm.app"; \
	codesign --verify --strict "$$tmp/JTerm.app"; \
	.build/publish "$$tmp/JTerm.app" "$(@:/Contents/MacOS/JTerm=)"

.build/test: Tests.c $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) $(CORE) Tests.c -o $@

.build/reference: Tests.c $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) -DM4TERM_REFERENCE $(CORE) Tests.c -o $@

test: .build/test
	.build/test

bench: .build/reference .build/test
	.build/reference
	.build/test

.build/throughput: Throughput.c
	mkdir -p .build
	$(CC) $(FLAGS) $< -o $@

.build/stress: Tests/Stress.c $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) $(CORE) $< -o $@

sanitize:
	mkdir -p .build
	$(CC) -Ivendor/include -Ivendor/src -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all $(CORE) Tests/Stress.c -o .build/checked
	.build/checked

check-app: $(CHECK_BIN)
	$<

.PHONY: all test sanitize bench check-app

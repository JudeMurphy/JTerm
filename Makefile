CC = /usr/bin/clang
export MACOSX_DEPLOYMENT_TARGET = 11.0
# Some lipo versions accept only one architecture per verification.
ARCHS = -arch arm64 -arch x86_64
FLAGS = $(ARCHS) -O3 -flto -Wl,-dead_strip -fstack-protector-strong -I. -Ivendor/include -Ivendor/src
RUSTFLAGS = --edition 2024 -O -C panic=abort -C lto=fat -C codegen-units=1
CORE = Terminal.c vendor/src/*.c .build/engine.a
HEADERS = *.h vendor/include/*.h vendor/src/*.h
APP = .build/JTerm.app
BIN = $(APP)/Contents/MacOS/JTerm
CHECK = .build/JTermChecks.app
CHECK_BIN = $(CHECK)/Contents/MacOS/JTerm
FRAMEWORKS = -framework Cocoa -framework Metal -framework QuartzCore -framework CoreText
FRAMEWORKS += -framework ApplicationServices -framework AVFoundation
all: $(BIN) agent jobs

.build/engine-%.a: Engine.rs Makefile rust-toolchain.toml
	mkdir -p .build
	rustc $(RUSTFLAGS) --crate-type staticlib --target $*-apple-darwin $< -o $@

.build/engine.a: .build/engine-aarch64.a .build/engine-x86_64.a
	lipo -create $^ -output $@

agent: .build/jterm-exec

JOBS_FLAGS = --locked --manifest-path Tools/Jobs/Cargo.toml --target-dir .build/jobs
JOBS_SOURCE = Tools/Jobs/Cargo.toml Tools/Jobs/Cargo.lock $(wildcard Tools/Jobs/src/*.rs)

jobs: .build/jterm-jobs

# The installed commands can point here. Only publish a complete, verified file.
# Tools/dyld-ro.plist makes loader memory read-only: a harder target, and about 34 page faults fewer per start.
.PRECIOUS: .build/jterm-jobs .build/jterm-exec
define publish_helper
	@set -eu; \
	tmp=$$(mktemp -d "$(@D)/.helper.XXXXXX"); \
	out="$$tmp/$(@F)"; \
	trap 'if test -f "$$out"; then rm -f "$$out"; fi; rmdir "$$tmp"' EXIT; \
	lipo=$$(xcrun --find lipo); \
	"$$lipo" -create $(1) -output "$$out"; \
	codesign --force --sign - --timestamp=none --entitlements Tools/dyld-ro.plist "$$out"; \
	archs=$$("$$lipo" -archs "$$out"); \
	case "$$archs" in "arm64 x86_64"|"x86_64 arm64") ;; \
	    *) echo "Expected arm64 and x86_64 in $@, got $$archs" >&2; exit 1 ;; esac; \
	codesign --verify --strict --all-architectures "$$out"; \
	test ! -d "$@"; \
	mv -f "$$out" "$@"
endef

.build/jterm-jobs: $(JOBS_SOURCE) Makefile rust-toolchain.toml
	cargo build $(JOBS_FLAGS) --release --bin jterm-jobs --target aarch64-apple-darwin --target x86_64-apple-darwin
	$(call publish_helper,.build/jobs/aarch64-apple-darwin/release/jterm-jobs .build/jobs/x86_64-apple-darwin/release/jterm-jobs)

test-jobs: jobs
	JTERM_JOBS="$(CURDIR)/.build/jterm-jobs" cargo test $(JOBS_FLAGS)

.build/jterm-exec-%: Tools/Exec.rs Info.plist Makefile rust-toolchain.toml
	mkdir -p .build
	version=$$(plutil -extract CFBundleShortVersionString raw Info.plist) && \
	JTERM_VERSION="$$version" rustc $(RUSTFLAGS) -C strip=symbols --target $*-apple-darwin $< -o $@

.build/jterm-exec: .build/jterm-exec-aarch64 .build/jterm-exec-x86_64
	$(call publish_helper,$^)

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
	lipo "$$tmp/JTerm.app/Contents/MacOS/JTerm" -verify_arch arm64; \
	lipo "$$tmp/JTerm.app/Contents/MacOS/JTerm" -verify_arch x86_64; \
	codesign --verify --strict --all-architectures "$$tmp/JTerm.app"; \
	.build/publish "$$tmp/JTerm.app" "$(@:/Contents/MacOS/JTerm=)"

.build/test: Tests.c $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) $(CORE) Tests.c -o $@

.build/reader-test: Tests/Reader.m Session.m $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) -fobjc-arc $(CORE) $< -framework Cocoa -o $@

.build/pressure-test: Tests/ReadPressure.m Session.m $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) -fobjc-arc $(CORE) $< -framework Cocoa -o $@

.build/render/Grid.metal: Grid.metal
	mkdir -p .build/render
	cp $< $@

.build/render/test: Tests/Render.m Renderer.m .build/render/Grid.metal $(CORE) $(HEADERS)
	$(CC) $(FLAGS) -fobjc-arc $(CORE) $< $(FRAMEWORKS) -o $@

.build/render/grid: Benchmarks/Grid.m Renderer.m .build/render/Grid.metal $(CORE) $(HEADERS)
	$(CC) $(FLAGS) -fobjc-arc $(CORE) Renderer.m $< $(FRAMEWORKS) -o $@

.build/render/typing: Tests/Typing.m *.m .build/render/Grid.metal $(CORE) $(HEADERS)
	$(CC) $(FLAGS) -DM4TERM_TEST -fobjc-arc $(CORE) Profiles.m Session.m Renderer.m $< $(FRAMEWORKS) -o $@

.build/reference: Tests.c $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) -DM4TERM_REFERENCE $(CORE) Tests.c -o $@

test: .build/test .build/reference .build/reader-test .build/pressure-test .build/render/test .build/render/typing .build/compare-test test-agent test-jobs
	python3 -I Tests/Publish.py
	python3 -I Tests/Benchmark.py
	.build/reference --check
	.build/test
	.build/reader-test
	.build/pressure-test
	.build/render/test
	.build/render/typing
	.build/compare-test

.build/exec-test: Tests/Exec.rs Makefile rust-toolchain.toml
	mkdir -p .build
	rustc --edition 2024 --test $< -o $@

test-agent: agent .build/exec-test
	.build/exec-test

.build/agent-bench: Benchmarks/agent.rs Makefile rust-toolchain.toml
	mkdir -p .build
	rustc --edition 2024 -O $< -o $@

bench: .build/reference .build/test
	.build/reference
	.build/test

.build/throughput: Throughput.c Makefile
	mkdir -p .build
	$(CC) $(FLAGS) $< -o $@

.build/stress: Tests/Stress.c $(CORE) $(HEADERS)
	mkdir -p .build
	$(CC) $(FLAGS) $(CORE) $< -o $@

sanitize: .build/engine.a
	mkdir -p .build
	$(CC) -Ivendor/include -Ivendor/src -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all $(CORE) Tests/Stress.c -o .build/checked
	.build/checked

.build/parser: Benchmarks/Parser.c $(CORE) $(HEADERS)
	$(CC) $(FLAGS) $(CORE) $< -o $@

.build/scrollback: Benchmarks/Scrollback.m $(CORE) $(HEADERS) *.m
	$(CC) $(FLAGS) -fobjc-arc $(CORE) Session.m Profiles.m Renderer.m $< $(FRAMEWORKS) -o $@

.build/compare-test: COMPARE_FLAGS = --test
.build/compare .build/compare-test: Benchmarks/compare.rs Makefile rust-toolchain.toml
	mkdir -p .build
	rustc --edition 2024 -O $(COMPARE_FLAGS) $< -o $@

check-permissions: $(CHECK_BIN)
	$< --check-permissions

check-app: $(CHECK_BIN)
	$<

.PHONY: all agent jobs test-jobs test test-agent sanitize bench check-app check-permissions

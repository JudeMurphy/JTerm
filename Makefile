CC = /usr/bin/clang
FLAGS = -arch arm64 -mcpu=apple-m4 -O3 -flto -fstack-protector-strong -Ivendor/include -Ivendor/src
CORE = Terminal.c vendor/src/*.c ascii.S
HEADERS = *.h vendor/include/*.h vendor/src/*.h
APP = .build/JTerm.app
BIN = $(APP)/Contents/MacOS/JTerm
FRAMEWORKS = -framework Cocoa -framework Metal -framework QuartzCore -framework CoreText
all: $(BIN)

$(BIN): $(CORE) $(HEADERS) *.m *.metal JTerm.sdef Info.plist JTerm.icns
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	$(CC) $(FLAGS) -fobjc-arc -Wall $(CORE) *.m $(FRAMEWORKS) -o $@
	cp Info.plist $(APP)/Contents/
	cp *.metal JTerm.sdef JTerm.icns vendor/LICENSE $(APP)/Contents/Resources/
	codesign --force --sign - $(APP)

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

CHECK = .build/JTermChecks.app
$(CHECK)/Contents/MacOS/JTerm: $(BIN) Tests/AppTests.m
	ditto $(APP) $(CHECK)
	plutil -replace CFBundleIdentifier -string local.judemurphy.JTermChecks $(CHECK)/Contents/Info.plist
	plutil -replace CFBundleName -string JTermChecks $(CHECK)/Contents/Info.plist
	$(CC) $(FLAGS) -DM4TERM_TEST -fobjc-arc -Wall $(CORE) Profiles.m Session.m Renderer.m Tests/AppTests.m $(FRAMEWORKS) -o $@
	codesign --force --sign - $(CHECK)

check-app: $(CHECK)/Contents/MacOS/JTerm
	$<

.PHONY: all test sanitize bench check-app

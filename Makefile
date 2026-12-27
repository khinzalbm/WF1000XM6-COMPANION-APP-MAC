# make            build the app            make test   run the offline checks
B = build
APP = $(B)/Codecast.app
TARGET = arm64-apple-macos15.0
CFLAGS = -O2 -w -target $(TARGET)
MODS = -I Sources/CLDAC/include -I Sources/CodecastBT/include
FW = -framework IOBluetooth -framework CoreBluetooth -framework CoreAudio -framework AVFoundation
SWIFT = swiftc -O -wmo -swift-version 5 -target $(TARGET) $(MODS)

LDAC = $(B)/ldaclib.o $(B)/ldacBT.o
OBJS = $(LDAC) $(B)/CodecastBT.o
DEC = $(patsubst Tests/CLDACDecoder/%.c,$(B)/dec_%.o,$(wildcard Tests/CLDACDecoder/*.c))
CORE = $(wildcard Sources/CodecastCore/*.swift)

all: $(APP)
$(B):
	mkdir -p $(B)
$(B)/%.o: Sources/CLDAC/src/%.c | $(B)
	clang $(CFLAGS) -I Sources/CLDAC/include -c $< -o $@
$(B)/dec_%.o: Tests/CLDACDecoder/%.c | $(B)
	clang $(CFLAGS) -c $< -o $@
$(B)/CodecastBT.o: Sources/CodecastBT/CodecastBT.m Sources/CodecastBT/include/CodecastBT.h | $(B)
	clang -O2 -Wall -fobjc-arc -target $(TARGET) -I Sources/CodecastBT/include -c $< -o $@
$(B)/Codecast: $(OBJS) $(CORE) $(wildcard Sources/App/*.swift)
	$(SWIFT) -module-name Codecast $(CORE) $(wildcard Sources/App/*.swift) $(OBJS) $(FW) -o $@
$(B)/selftest: $(OBJS) $(DEC) $(CORE) Tests/SelfTest/main.swift
	$(SWIFT) -module-name SelfTest -I Tests/CLDACDecoder/include $(CORE) Tests/SelfTest/main.swift $(OBJS) $(DEC) $(FW) -o $@
# Without the requirement, macOS ties its permissions to this exact build and asks again after each one.
$(APP): $(B)/Codecast Support/Info.plist Makefile
	rm -rf $(APP); mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(B)/Codecast $(APP)/Contents/MacOS/; cp Support/Info.plist $(APP)/Contents/; cp -R Licenses $(APP)/Contents/Resources/
	codesign --force --sign - --requirements '=designated => identifier "local.codecast.app"' $(APP)
test: $(B)/selftest
	$(B)/selftest
.PHONY: all test

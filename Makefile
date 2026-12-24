CC ?= cc
SWIFTC ?= swiftc
CFLAGS ?= -std=c11 -fblocks -Wall -Wextra -Werror -O2
LDFLAGS ?= -framework IOKit -framework CoreFoundation -lIOReport

COMMON_SRCS = src/smc.c src/gpu.c src/sensors.c
COMMON_HDRS = src/smc.h src/gpu.h src/sensors.h
CLI_SRCS = src/main.c src/probe.c src/hold.c $(COMMON_SRCS)
DAEMON_SRCS = src/daemon.c src/daemon_log.c $(COMMON_SRCS)
APP_SWIFT_SRCS = app/AnemokeyApp.swift app/EventLogger.swift
APP_BIN = build/Anemokey.app/Contents/MacOS/Anemokey

.PHONY: all cli daemon app clean

all: cli daemon app

cli: build/anemokey

daemon: build/anemokeyd

app: $(APP_BIN)

build/anemokey: $(CLI_SRCS) $(COMMON_HDRS) src/probe.h src/hold.h
	mkdir -p build
	$(CC) $(CFLAGS) -o $@.tmp $(CLI_SRCS) $(LDFLAGS)
	mv -f $@.tmp $@

build/anemokeyd: $(DAEMON_SRCS) $(COMMON_HDRS) src/daemon_log.h
	mkdir -p build
	$(CC) $(CFLAGS) -o $@.tmp $(DAEMON_SRCS) $(LDFLAGS)
	mv -f $@.tmp $@

app/AppIcon.icns: scripts/render-icon.swift
	swift scripts/render-icon.swift $@

$(APP_BIN): $(APP_SWIFT_SRCS) app/Anemokey-Bridging-Header.h app/Info.plist app/AppIcon.icns $(COMMON_SRCS) $(COMMON_HDRS) build/anemokeyd
	mkdir -p build/obj build/Anemokey.app/Contents/MacOS build/Anemokey.app/Contents/Resources
	$(CC) $(CFLAGS) -c src/smc.c -o build/obj/smc.o
	$(CC) $(CFLAGS) -c src/gpu.c -o build/obj/gpu.o
	$(CC) $(CFLAGS) -c src/sensors.c -o build/obj/sensors.o
	$(SWIFTC) -O -parse-as-library \
		-import-objc-header app/Anemokey-Bridging-Header.h \
		$(APP_SWIFT_SRCS) \
		build/obj/smc.o build/obj/gpu.o build/obj/sensors.o \
		-framework AppKit -framework SwiftUI -framework IOKit -framework CoreFoundation -lIOReport \
		-o $@.tmp
	mv -f $@.tmp $@
	cp build/anemokeyd build/Anemokey.app/Contents/MacOS/anemokeyd.tmp
	chmod 0755 build/Anemokey.app/Contents/MacOS/anemokeyd.tmp
	mv -f build/Anemokey.app/Contents/MacOS/anemokeyd.tmp build/Anemokey.app/Contents/MacOS/anemokeyd
	cp app/AppIcon.icns build/Anemokey.app/Contents/Resources/AppIcon.icns.tmp
	mv -f build/Anemokey.app/Contents/Resources/AppIcon.icns.tmp build/Anemokey.app/Contents/Resources/AppIcon.icns
	cp app/Info.plist build/Anemokey.app/Contents/Info.plist.tmp
	mv -f build/Anemokey.app/Contents/Info.plist.tmp build/Anemokey.app/Contents/Info.plist
	codesign --force --sign - build/Anemokey.app/Contents/MacOS/anemokeyd
	codesign --force --sign - build/Anemokey.app
	touch build/Anemokey.app

clean:
	rm -rf build

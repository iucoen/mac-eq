CC = xcrun clang
CFLAGS = -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.2
DSP = filter.c eq.c
HEADERS = filter.h eq.h audio_common.h dac_settings.h
APP = mac-eq.app/Contents

all: $(APP)/MacOS/mac-eq

$(APP)/MacOS/mac-eq: App.m ResponseView.m ResponseView.h route.m route.h $(DSP) $(HEADERS) Info.plist
	mkdir -p $(APP)/MacOS
	cp Info.plist $(APP)/Info.plist
	$(CC) $(CFLAGS) -fobjc-arc App.m ResponseView.m route.m $(DSP) -framework Cocoa -framework ApplicationServices -framework CoreAudio -o $@
	codesign --force --sign - mac-eq.app

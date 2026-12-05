CC = xcrun clang
CFLAGS = -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.2
DSP_OBJECTS = output_dsp.o eq.o fir.o fft-convolute.o fft-real.o
OBJC_OBJECTS = App.o WalkPlayProfile.o WaveIR.o ResponseView.o route.o
TESTS = fft_resample_test fft_convolute_test fir_stream_test
TEST_OBJECTS = $(TESTS:=.o)
OBJECTS = $(OBJC_OBJECTS) $(DSP_OBJECTS) $(TEST_OBJECTS)
CODESIGN_IDENTITY ?= -
APP = mac-eq.app/Contents

.PHONY: all clean
all: $(APP)/MacOS/mac-eq

$(APP)/MacOS/mac-eq: $(OBJC_OBJECTS) $(DSP_OBJECTS) Info.plist AppIcon.icns
	mkdir -p $(APP)/MacOS $(APP)/Resources
	cp AppIcon.icns $(APP)/Resources/
	cp Info.plist $(APP)/Info.plist
	$(CC) $(CFLAGS) -fobjc-arc $(OBJC_OBJECTS) $(DSP_OBJECTS) -framework UniformTypeIdentifiers -framework AudioToolbox -framework Cocoa -framework IOKit -framework Security -framework ApplicationServices -framework CoreAudio -o $@
	codesign --force --sign "$(CODESIGN_IDENTITY)" mac-eq.app
	touch mac-eq.app

$(OBJC_OBJECTS): %.o: %.m Makefile
	$(CC) $(CPPFLAGS) $(CFLAGS) -fobjc-arc -MMD -MP -c $< -o $@

$(DSP_OBJECTS) $(TEST_OBJECTS): %.o: %.c Makefile
	$(CC) $(CPPFLAGS) $(CFLAGS) -ffast-math -fno-finite-math-only -Wno-missing-field-initializers -MMD -MP -c $< -o $@

-include $(OBJECTS:.o=.d)

$(TESTS): %: %.o $(DSP_OBJECTS)

clean:
	$(RM) $(OBJECTS) $(OBJECTS:.o=.d) $(TESTS)
	$(RM) -r mac-eq.app

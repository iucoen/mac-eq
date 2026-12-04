CC = xcrun clang
CFLAGS = -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.2
DSP = output_dsp.c eq.c
HEADERS = output_dsp.h eq.h audio_common.h dac_settings.h
CODESIGN_IDENTITY ?= -
APP = mac-eq.app/Contents

all: $(APP)/MacOS/mac-eq

$(APP)/MacOS/mac-eq: App.m WalkPlayProfile.m WaveIR.m WaveIR.h WalkPlayProfile.h fir.h fir.o fft-convolute.o fft-real.o ResponseView.m ResponseView.h route.m route.h $(DSP) $(HEADERS) Info.plist AppIcon.icns WalkPlayModels.h
	mkdir -p $(APP)/MacOS $(APP)/Resources
	cp AppIcon.icns $(APP)/Resources/
	cp Info.plist $(APP)/Info.plist
	$(CC) $(CFLAGS) -fobjc-arc App.m WalkPlayProfile.m WaveIR.m fir.o fft-convolute.o fft-real.o ResponseView.m route.m $(DSP) -framework UniformTypeIdentifiers -framework AudioToolbox -framework Cocoa -framework IOKit -framework Security -framework ApplicationServices -framework CoreAudio -o $@
	codesign --force --sign "$(CODESIGN_IDENTITY)" mac-eq.app
	touch mac-eq.app

fft-real.o fft-convolute.o: CFLAGS += -Wno-missing-field-initializers -ffast-math
fft_resample_test fft_convolute_test: fft-convolute.o fft-real.o

fir.o fft-convolute.o: fft-convolute.h fft-real.h
fft-real.o: fft-real.h fft-impl.h fft-twiddle.h
fir.o: fir.h lowpass-data.h
fir.o: CFLAGS += -Wno-missing-field-initializers
fir_stream_test: fir.o fft-convolute.o fft-real.o

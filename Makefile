CC := clang
CFLAGS := -O2 -g -Wall -Wextra -Werror -arch arm64 -fobjc-arc
CAPTURE_MACOS_MIN ?= $(shell sw_vers -productVersion | cut -d. -f1).0
USB_FRAMEWORKS := -framework Foundation -framework IOKit -framework IOUSBHost
VIDEO_SOURCES := Sources/IGUSB.m Sources/IGDecoder.m Sources/IGFields.m Sources/IGVideoCapture.m
RECORD_SOURCES := Sources/IGAudio.m Sources/IGPacketQueue.m Sources/IGNutWriter.m Sources/IGRecording.m Sources/IGFFmpeg.m
FFMPEG_PREFIX ?= $(shell brew --prefix ffmpeg)
FFMPEG_LIBS := -L"$(FFMPEG_PREFIX)/lib" -lavformat -lavcodec -lavutil
.PHONY: all test clean

all: build/igrabber

build/igrabber: Sources/main.m $(VIDEO_SOURCES) $(RECORD_SOURCES) $(wildcard Sources/*.h) Makefile
	mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) -mmacosx-version-min=$(CAPTURE_MACOS_MIN) -I"$(FFMPEG_PREFIX)/include" $(filter %.m,$^) $(LDFLAGS) $(USB_FRAMEWORKS) \
		-framework AudioToolbox -framework CoreAudio $(FFMPEG_LIBS) -o $@

test: build/test-video
	build/test-video

build/test-video: Tests/Video.m Sources/IGFields.m Sources/IGVideo.h Makefile
	mkdir -p "$(@D)"
	$(CC) $(CPPFLAGS) $(CFLAGS) -mmacosx-version-min=$(CAPTURE_MACOS_MIN) -ISources $(filter %.m,$^) $(LDFLAGS) \
		-framework Foundation -o "$@"

clean:
	rm -f build/igrabber build/test-video

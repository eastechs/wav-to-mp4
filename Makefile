TARGET := build/wav-to-mp4
SOURCES := src/main.mm src/audio.mm src/render.mm
FRAMEWORKS := AudioToolbox AVFoundation CoreGraphics CoreMedia CoreText CoreVideo Foundation

.PHONY: all test clean

all: $(TARGET)

$(TARGET): $(SOURCES) src/audiogram.h Makefile
	mkdir -p build
	xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -O2 \
		-Wall -Wextra -Werror -arch arm64 -mmacosx-version-min=15.0 \
		$(foreach framework,$(FRAMEWORKS),-framework $(framework)) $(SOURCES) -o $@

test: all
	python3 tests/check_cli.py $(TARGET)

clean:
	rm -f $(TARGET)

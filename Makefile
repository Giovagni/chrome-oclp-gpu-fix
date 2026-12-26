ARCH      ?= x86_64
MINOS     ?= 11.0
CFLAGS    := -O2 -arch $(ARCH) -mmacosx-version-min=$(MINOS) -Wall
BUILD     := build

all: $(BUILD)/liblegacymetalshim.dylib $(BUILD)/gpu_launcher

$(BUILD)/liblegacymetalshim.dylib: src/legacy_metal_shim.m | $(BUILD)
	clang $(CFLAGS) -fobjc-arc -dynamiclib \
	  -framework Foundation -framework Metal -framework IOKit -o $@ $<
	codesign --force --sign - $@

$(BUILD)/gpu_launcher: src/gpu_launcher.c | $(BUILD)
	clang $(CFLAGS) -o $@ $<
	codesign --force --sign - $@

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)

.PHONY: all clean

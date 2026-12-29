# Pure C/ObjC Metal OpenFX 1.4 bundle build (zero C++, zero Blackmagic C++ SDK wrappers).
OFX_INC := /Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/OpenFX/OpenFX-1.4/include
BUILD_DIR := ../build/ofx
BUNDLE_DIR := ../build/BloodshotFusion.ofx.bundle
MACOS_DIR := $(BUNDLE_DIR)/Contents/MacOS
DYLIB := ../build/libbf_host.dylib

all: $(MACOS_DIR)/BloodshotFusion.ofx

$(BUILD_DIR)/bf_ofx_metal.o: bf_ofx_metal.m
	mkdir -p $(BUILD_DIR)
	/usr/bin/clang -c bf_ofx_metal.m -o $@ -O2 -Wall -Wextra -fobjc-arc -fvisibility=hidden -arch arm64 -I"$(OFX_INC)"

$(MACOS_DIR)/BloodshotFusion.ofx: $(BUILD_DIR)/bf_ofx_metal.o $(DYLIB) Info.plist
	mkdir -p $(MACOS_DIR)
	/usr/bin/clang $(BUILD_DIR)/bf_ofx_metal.o -o $@ -bundle -fobjc-arc -fvisibility=hidden -arch arm64 -framework Metal -framework Foundation
	cp Info.plist $(BUNDLE_DIR)/Contents/Info.plist
	cp $(DYLIB) $(MACOS_DIR)/libbf_host.dylib
	codesign --force --sign - $(MACOS_DIR)/libbf_host.dylib
	codesign --force --sign - $@

clean:
	rm -rf $(BUILD_DIR) $(BUNDLE_DIR)

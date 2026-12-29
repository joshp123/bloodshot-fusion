RESOLVE_OFX := /Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/OpenFX
CXX := /usr/bin/clang++
ARCH := -arch arm64
CXXFLAGS := -O2 -std=c++17 -fvisibility=hidden $(ARCH) -I"$(RESOLVE_OFX)/OpenFX-1.4/include" -I"$(RESOLVE_OFX)/Support/include"
LDFLAGS := -bundle -fvisibility=hidden $(ARCH) -F/Library/Frameworks -framework Metal -framework Foundation -framework AppKit

SUPPORT_NAMES := ofxsCore ofxsImageEffect ofxsInteract ofxsLog ofxsMultiThread ofxsParams ofxsProperty ofxsPropertyValidation
BUNDLE := ../build/BFTweet.ofx.bundle

all: $(BUNDLE)/Contents/MacOS/BFTweet.ofx

../build/ofx:
	mkdir -p ../build/ofx

../build/ofx/BFTweetOFX.o: BFTweetOFX.cpp | ../build/ofx
	$(CXX) -c "$<" -o "$@" $(CXXFLAGS)

../build/ofx/BFGraphicsOFX.o: BFGraphicsOFX.cpp | ../build/ofx
	$(CXX) -c "$<" -o "$@" $(CXXFLAGS)

../build/ofx/BFTweetMetal.o: BFTweetMetal.mm | ../build/ofx
	$(CXX) -c "$<" -o "$@" $(CXXFLAGS)

$(BUNDLE)/Contents/MacOS/BFTweet.ofx: ../build/ofx/BFTweetOFX.o ../build/ofx/BFGraphicsOFX.o ../build/ofx/BFTweetMetal.o Info.plist ../build/libbf_tweet.dylib | ../build/ofx
	for n in $(SUPPORT_NAMES); do \
		if [ ! -f "../build/ofx/$$n.o" ]; then \
			$(CXX) -c "$(RESOLVE_OFX)/Support/Library/$$n.cpp" -o "../build/ofx/$$n.o" $(CXXFLAGS) || exit 1; \
		fi; \
	done
	mkdir -p $(BUNDLE)/Contents/MacOS
	$(CXX) ../build/ofx/BFTweetOFX.o ../build/ofx/BFGraphicsOFX.o ../build/ofx/BFTweetMetal.o $(patsubst %,../build/ofx/%.o,$(SUPPORT_NAMES)) -o $(BUNDLE)/Contents/MacOS/BFTweet.ofx $(LDFLAGS)
	cp Info.plist $(BUNDLE)/Contents/Info.plist
	cp ../build/libbf_tweet.dylib $(BUNDLE)/Contents/MacOS/libbf_tweet.dylib
	codesign --force --sign - $(BUNDLE)/Contents/MacOS/libbf_tweet.dylib
	codesign --force --sign - $(BUNDLE)/Contents/MacOS/BFTweet.ofx

clean:
	rm -rf ../build/ofx $(BUNDLE)

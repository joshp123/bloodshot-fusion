#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <mutex>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

#include "ofxsImageEffect.h"
#include "ofxsMultiThread.h"
#include "ofxsProcessing.h"
#include "ofxsLog.h"

#define kPluginName "BF Bloodshot Tweet"
#define kPluginGrouping "Bloodshot Fusion"
#define kPluginDescription "Native Bloodshot X/Tweet renderer with live Chirp reflow and Metal compositing"
#define kPluginIdentifier "com.bloodshotfusion.BFTweet"
#define kPluginVersionMajor 1
#define kPluginVersionMinor 0

extern "C" uint8_t* BFTweetAcquireMetalUploadBuffer(void* p_CmdQ, size_t byteLen, void** outMtlBuf);
extern "C" void BFTweetRunMetalComposite(
    void* p_CmdQ, int p_Width, int p_Height, int p_ColorSpace, int p_CompositeOver,
    const float* p_Input, void* p_BgraMtlBuf, float* p_Output);

// Shared across all Bloodshot OpenFX plugins (BFTweet + BF{Picture,Chart,Passage,Speaker,Note})
// because all plugins serialize access to the shared per-device Metal upload buffer.
std::mutex g_BFMetalDispatchMutex;

namespace {

using FnOpen = uint64_t (*)(const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, uint32_t, uint32_t);
using FnRender = int32_t (*)(uint64_t, const uint8_t*, size_t, uint8_t*, size_t);
using FnClose = int32_t (*)(uint64_t);
using FnThreadEnter = int32_t (*)();

struct BloodshotLib {
    void* dl = nullptr;
    FnOpen open = nullptr;
    FnRender render = nullptr;
    FnClose close = nullptr;
    FnThreadEnter thread_enter = nullptr;
    bool loaded = false;

    bool ensureLoaded() {
        if (loaded) return (dl != nullptr);
        loaded = true;

        std::vector<std::string> candidates;
        if (const char* envPath = std::getenv("BF_TWEET_DYLIB")) {
            if (envPath[0] != '\0') candidates.emplace_back(envPath);
        }
        static int s_Anchor = 0;
        Dl_info info;
        if (dladdr(&s_Anchor, &info) && info.dli_fname) {
            std::string selfPath(info.dli_fname);
            size_t slash = selfPath.find_last_of('/');
            if (slash != std::string::npos) {
                candidates.emplace_back(selfPath.substr(0, slash) + "/libbf_tweet.dylib");
            }
        }

        for (const auto& path : candidates) {
            void* h = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
            if (!h) continue;
            auto fOpen = reinterpret_cast<FnOpen>(dlsym(h, "bf_tweet_open"));
            auto fRender = reinterpret_cast<FnRender>(dlsym(h, "bf_tweet_render"));
            auto fClose = reinterpret_cast<FnClose>(dlsym(h, "bf_tweet_close"));
            auto fEnter = reinterpret_cast<FnThreadEnter>(dlsym(h, "blood_thread_enter"));
            if (fOpen && fRender && fClose) {
                dl = h;
                open = fOpen;
                render = fRender;
                close = fClose;
                thread_enter = fEnter;
                return true;
            }
            dlclose(h);
        }
        fprintf(stderr, "BFTweetOFX: failed to load libbf_tweet.dylib\n");
        return false;
    }
};

struct SessionEntry {
    uint64_t handle = 0;
    std::string frameKey;
    std::vector<uint8_t> bgra;
    uint64_t lastUsed = 0;
};

struct RenderCache {
    std::mutex mu;
    BloodshotLib lib;
    std::unordered_map<std::string, SessionEntry> sessions;
    uint64_t clock = 0;
    static constexpr size_t kMaxSessions = 8;

    bool renderInto(
        const std::string& postsDir,
        const std::string& fontsDir,
        const std::string& url,
        const std::string& backdropImg,
        const std::string& controls,
        int w, int h,
        uint8_t* dstBgra,
        bool* outWasCacheHit)
    {
        std::lock_guard<std::mutex> lock(mu);
        if (!lib.ensureLoaded()) return false;
        if (lib.thread_enter) lib.thread_enter();

        const size_t need = static_cast<size_t>(w) * static_cast<size_t>(h) * 4;
        std::string sKey = postsDir + "|" + fontsDir + "|" + url + "|" + backdropImg + "|" + std::to_string(w) + "x" + std::to_string(h);

        auto it = sessions.find(sKey);
        if (it == sessions.end()) {
            // Evict least-recently-used session if at capacity so transitions between 2+ tweets stay 100% hot.
            if (sessions.size() >= kMaxSessions) {
                auto victim = sessions.begin();
                for (auto cur = sessions.begin(); cur != sessions.end(); ++cur) {
                    if (cur->second.lastUsed < victim->second.lastUsed) victim = cur;
                }
                if (victim->second.handle != 0) lib.close(victim->second.handle);
                sessions.erase(victim);
            }
            uint64_t hnd = lib.open(
                reinterpret_cast<const uint8_t*>(postsDir.data()), postsDir.size(),
                reinterpret_cast<const uint8_t*>(fontsDir.data()), fontsDir.size(),
                reinterpret_cast<const uint8_t*>(url.data()), url.size(),
                reinterpret_cast<const uint8_t*>(backdropImg.data()), backdropImg.size(),
                static_cast<uint32_t>(w), static_cast<uint32_t>(h));
            if (hnd == 0) return false;
            SessionEntry entry;
            entry.handle = hnd;
            entry.bgra.assign(need, 0);
            entry.lastUsed = ++clock;
            it = sessions.emplace(sKey, std::move(entry)).first;
        }

        SessionEntry& entry = it->second;
        entry.lastUsed = ++clock;
        if (entry.bgra.size() != need) {
            entry.bgra.assign(need, 0);
            entry.frameKey.clear();
        }

        std::string fKey = sKey + "||" + controls;
        if (entry.frameKey != fKey) {
            int32_t rc = lib.render(
                entry.handle,
                reinterpret_cast<const uint8_t*>(controls.data()), controls.size(),
                entry.bgra.data(), entry.bgra.size());
            if (rc != 0) return false;
            entry.frameKey = fKey;
            if (outWasCacheHit) *outWasCacheHit = false;
        } else {
            if (outWasCacheHit) *outWasCacheHit = true;
        }
        if (dstBgra) {
            std::memcpy(dstBgra, entry.bgra.data(), need);
        }
        return true;
    }

    ~RenderCache() {
        std::lock_guard<std::mutex> lock(mu);
        for (auto& kv : sessions) {
            if (kv.second.handle != 0 && lib.close) {
                lib.close(kv.second.handle);
                kv.second.handle = 0;
            }
        }
        sessions.clear();
    }
};

static RenderCache g_Cache;

inline float srgbToLinear(float v) {
    if (v <= 0.0f) return 0.0f;
    if (v >= 1.0f) return 1.0f;
    return (v <= 0.04045f) ? (v / 12.92f) : std::pow((v + 0.055f) / 1.055f, 2.4f);
}

struct TweetParams {
    std::string postsDir;
    std::string fontsDir;
    std::string url;
    std::string backdropImage;
    std::string controls;
    int colorSpace = 0;
    int compositeOver = 0;
};

class BFTweetProcessor : public OFX::ImageProcessor {
public:
    explicit BFTweetProcessor(OFX::ImageEffect& p_Instance)
        : OFX::ImageProcessor(p_Instance), _srcImg(nullptr) {}

    void setSrcImg(OFX::Image* p_SrcImg) { _srcImg = p_SrcImg; }
    void setParams(const TweetParams& p) { _params = p; }

    void processImagesMetal() override {
        const OfxRectI& bounds = _dstImg->getBounds();
        const int w = bounds.x2 - bounds.x1;
        const int h = bounds.y2 - bounds.y1;
        if (w <= 0 || h <= 0) return;

        std::lock_guard<std::mutex> metalLock(g_BFMetalDispatchMutex);
        const size_t byteLen = static_cast<size_t>(w) * static_cast<size_t>(h) * 4;
        void* mtlBuf = nullptr;
        uint8_t* uploadPtr = BFTweetAcquireMetalUploadBuffer(_pMetalCmdQ, byteLen, &mtlBuf);
        if (!uploadPtr || !mtlBuf) return;

        bool hit = false;
        if (!g_Cache.renderInto(
                _params.postsDir, _params.fontsDir, _params.url, _params.backdropImage,
                _params.controls, w, h, uploadPtr, &hit)) {
            std::memset(uploadPtr, 0, byteLen);
        }

        const float* input = _srcImg ? static_cast<const float*>(_srcImg->getPixelData()) : nullptr;
        float* output = static_cast<float*>(_dstImg->getPixelData());
        BFTweetRunMetalComposite(
            _pMetalCmdQ, w, h, _params.colorSpace, (input && _params.compositeOver) ? 1 : 0,
            input ? input : output, mtlBuf, output);
    }

    void multiThreadProcessImages(OfxRectI p_ProcWindow) override {
        const OfxRectI& bounds = _dstImg->getBounds();
        const int w = bounds.x2 - bounds.x1;
        const int h = bounds.y2 - bounds.y1;
        if (w <= 0 || h <= 0) return;

        std::vector<uint8_t> localBgra(static_cast<size_t>(w) * static_cast<size_t>(h) * 4, 0);
        g_Cache.renderInto(
            _params.postsDir, _params.fontsDir, _params.url, _params.backdropImage,
            _params.controls, w, h, localBgra.data(), nullptr);

        for (int y = p_ProcWindow.y1; y < p_ProcWindow.y2; ++y) {
            if (_effect.abort()) break;
            float* dstPix = static_cast<float*>(_dstImg->getPixelAddress(p_ProcWindow.x1, y));
            const int srcY = (h - 1) - (y - bounds.y1);
            for (int x = p_ProcWindow.x1; x < p_ProcWindow.x2; ++x) {
                const int sx = x - bounds.x1;
                const uint8_t* p = &localBgra[(srcY * w + sx) * 4];
                const float a = static_cast<float>(p[3]) / 255.0f;
                float r = 0.0f, g = 0.0f, b = 0.0f;
                if (a > 1e-5f) {
                    const float inv = 1.0f / (255.0f * a);
                    const float sr = p[2] * inv;
                    const float sg = p[1] * inv;
                    const float sb = p[0] * inv;
                    if (_params.colorSpace == 2) {
                        r = sr; g = sg; b = sb;
                    } else {
                        const float lr = srgbToLinear(sr);
                        const float lg = srgbToLinear(sg);
                        const float lb = srgbToLinear(sb);
                        if (_params.colorSpace == 0) {
                            r = 0.562767456f * lr + 0.323516589f * lg + 0.113715955f * lb;
                            g = 0.077754635f * lr + 0.749577346f * lg + 0.172668019f * lb;
                            b = 0.064669200f * lr + 0.191998692f * lg + 0.743332108f * lb;
                        } else {
                            r = lr; g = lg; b = lb;
                        }
                    }
                }
                const float* srcPix = (_srcImg && _params.compositeOver)
                    ? static_cast<const float*>(_srcImg->getPixelAddress(x, y)) : nullptr;
                if (srcPix) {
                    const float invA = 1.0f - a;
                    dstPix[0] = r * a + srcPix[0] * invA;
                    dstPix[1] = g * a + srcPix[1] * invA;
                    dstPix[2] = b * a + srcPix[2] * invA;
                    dstPix[3] = a + srcPix[3] * invA;
                } else {
                    dstPix[0] = r * a;
                    dstPix[1] = g * a;
                    dstPix[2] = b * a;
                    dstPix[3] = a;
                }
                dstPix += 4;
            }
        }
    }

private:
    OFX::Image* _srcImg;
    TweetParams _params;
};

class BFTweetEffect : public OFX::ImageEffect {
public:
    explicit BFTweetEffect(OfxImageEffectHandle p_Handle) : OFX::ImageEffect(p_Handle) {
        _dstClip = fetchClip(kOfxImageEffectOutputClipName);
        _srcClip = fetchClip(kOfxImageEffectSimpleSourceClipName);
        _postsDir = fetchStringParam("PostsDir");
        _fontsDir = fetchStringParam("FontsDir");
        _tweetUrl = fetchStringParam("TweetURL");
        _boxWidth = fetchDoubleParam("BoxWidth");
        _textSize = fetchDoubleParam("TextSize");
        _maxHeight = fetchDoubleParam("MaxHeight");
        _posX = fetchDoubleParam("PosX");
        _posY = fetchDoubleParam("PosY");
        _corners = fetchDoubleParam("Corners");
        _backdrop = fetchChoiceParam("Backdrop");
        _backdropImage = fetchStringParam("BackdropImage");
        _includeQuote = fetchBooleanParam("IncludeQuote");
        _includePicture = fetchBooleanParam("IncludePicture");
        _includeNote = fetchBooleanParam("IncludeNote");
        _showViews = fetchBooleanParam("ShowViews");
        _scroll = fetchDoubleParam("Scroll");
        _highlightPhrase = fetchStringParam("HighlightPhrase");
        _highlightProgress = fetchDoubleParam("HighlightProgress");
        _highlightAccent = fetchChoiceParam("HighlightAccent");
        _colorSpace = fetchChoiceParam("ColorSpace");
        _compositeOver = fetchBooleanParam("CompositeOverInput");
    }

    void render(const OFX::RenderArguments& p_Args) override {
        if ((_dstClip->getPixelDepth() == OFX::eBitDepthFloat) && (_dstClip->getPixelComponents() == OFX::ePixelComponentRGBA)) {
            BFTweetProcessor proc(*this);
            std::unique_ptr<OFX::Image> dst(_dstClip->fetchImage(p_Args.time));
            std::unique_ptr<OFX::Image> src(_srcClip ? _srcClip->fetchImage(p_Args.time) : nullptr);

            TweetParams tp;
            _postsDir->getValueAtTime(p_Args.time, tp.postsDir);
            _fontsDir->getValueAtTime(p_Args.time, tp.fontsDir);
            _tweetUrl->getValueAtTime(p_Args.time, tp.url);
            _backdropImage->getValueAtTime(p_Args.time, tp.backdropImage);

            const double boxW = _boxWidth->getValueAtTime(p_Args.time);
            const double textSz = _textSize->getValueAtTime(p_Args.time);
            const double maxH = _maxHeight->getValueAtTime(p_Args.time);
            const double posX = _posX->getValueAtTime(p_Args.time);
            const double posY = _posY->getValueAtTime(p_Args.time);
            const double corners = _corners->getValueAtTime(p_Args.time);
            int bgChoice = 0;
            _backdrop->getValueAtTime(p_Args.time, bgChoice);
            const bool incQuote = _includeQuote->getValueAtTime(p_Args.time);
            const bool incPic = _includePicture->getValueAtTime(p_Args.time);
            const bool incNote = _includeNote->getValueAtTime(p_Args.time);
            const bool showViews = _showViews->getValueAtTime(p_Args.time);
            const double scroll = _scroll->getValueAtTime(p_Args.time);
            const double scrollPrev = _scroll->getValueAtTime(p_Args.time - 0.5);
            const double scrollNext = _scroll->getValueAtTime(p_Args.time + 0.5);
            const double scrollVel = scrollNext - scrollPrev;
            std::string hlPhrase;
            _highlightPhrase->getValueAtTime(p_Args.time, hlPhrase);
            std::string hlClean;
            hlClean.reserve(hlPhrase.size());
            for (char c : hlPhrase) {
                if (c != '\r' && c != '\n') hlClean.push_back(c);
            }
            const double hlProg = _highlightProgress->getValueAtTime(p_Args.time);
            int hlAcc = 0;
            _highlightAccent->getValueAtTime(p_Args.time, hlAcc);
            _colorSpace->getValueAtTime(p_Args.time, tp.colorSpace);
            tp.compositeOver = _compositeOver->getValueAtTime(p_Args.time) ? 1 : 0;

            const char* bgStr = (bgChoice == 2) ? "image" : (bgChoice == 1 ? "color" : "clear");
            std::ostringstream ss;
            ss.precision(6);
            ss << "url=" << tp.url << "\n"
               << "box_width=" << boxW << "\n"
               << "text_size=" << textSz << "\n"
               << "max_height=" << maxH << "\n"
               << "pos_x=" << posX << "\n"
               << "pos_y=" << posY << "\n"
               << "corners=" << corners << "\n"
               << "backdrop=" << bgStr << "\n"
               << "backdrop_image=" << tp.backdropImage << "\n"
               << "include_quoted_tweet=" << (incQuote ? "true" : "false") << "\n"
               << "include_picture=" << (incPic ? "true" : "false") << "\n"
               << "include_community_note=" << (incNote ? "true" : "false") << "\n"
               << "show_view_metrics=" << (showViews ? "true" : "false") << "\n"
               << "scroll=" << scroll << "\n"
               << "scroll_vel=" << scrollVel << "\n"
               << "highlight_phrase=" << hlClean << "\n"
               << "highlight_progress=" << hlProg << "\n"
               << "highlight_accent=" << hlAcc << "\n";
            tp.controls = ss.str();

            proc.setDstImg(dst.get());
            proc.setSrcImg(src.get());
            proc.setGPURenderArgs(p_Args);
            proc.setRenderWindow(p_Args.renderWindow);
            proc.setParams(tp);
            proc.process();
        } else {
            OFX::throwSuiteStatusException(kOfxStatErrUnsupported);
        }
    }

private:
    OFX::Clip* _dstClip;
    OFX::Clip* _srcClip;
    OFX::StringParam* _postsDir;
    OFX::StringParam* _fontsDir;
    OFX::StringParam* _tweetUrl;
    OFX::DoubleParam* _boxWidth;
    OFX::DoubleParam* _textSize;
    OFX::DoubleParam* _maxHeight;
    OFX::DoubleParam* _posX;
    OFX::DoubleParam* _posY;
    OFX::DoubleParam* _corners;
    OFX::ChoiceParam* _backdrop;
    OFX::StringParam* _backdropImage;
    OFX::BooleanParam* _includeQuote;
    OFX::BooleanParam* _includePicture;
    OFX::BooleanParam* _includeNote;
    OFX::BooleanParam* _showViews;
    OFX::DoubleParam* _scroll;
    OFX::StringParam* _highlightPhrase;
    OFX::DoubleParam* _highlightProgress;
    OFX::ChoiceParam* _highlightAccent;
    OFX::ChoiceParam* _colorSpace;
    OFX::BooleanParam* _compositeOver;
};

class BFTweetFactory : public OFX::PluginFactoryHelper<BFTweetFactory> {
public:
    BFTweetFactory()
        : OFX::PluginFactoryHelper<BFTweetFactory>(kPluginIdentifier, kPluginVersionMajor, kPluginVersionMinor) {}

    void describe(OFX::ImageEffectDescriptor& p_Desc) override {
        p_Desc.setLabels(kPluginName, kPluginName, kPluginName);
        p_Desc.setPluginGrouping(kPluginGrouping);
        p_Desc.setPluginDescription(kPluginDescription);
        p_Desc.addSupportedContext(OFX::eContextFilter);
        p_Desc.addSupportedContext(OFX::eContextGeneral);
        p_Desc.addSupportedBitDepth(OFX::eBitDepthFloat);
        p_Desc.setSingleInstance(false);
        p_Desc.setHostFrameThreading(false);
        p_Desc.setSupportsMultiResolution(false);
        p_Desc.setSupportsTiles(false);
        p_Desc.setTemporalClipAccess(false);
        p_Desc.setRenderTwiceAlways(false);
        p_Desc.setSupportsMultipleClipPARs(false);
#ifdef __APPLE__
        p_Desc.setSupportsMetalRender(true);
#endif
    }

    void describeInContext(OFX::ImageEffectDescriptor& p_Desc, OFX::ContextEnum) override {
        OFX::ClipDescriptor* srcClip = p_Desc.defineClip(kOfxImageEffectSimpleSourceClipName);
        srcClip->addSupportedComponent(OFX::ePixelComponentRGBA);
        srcClip->setTemporalClipAccess(false);
        srcClip->setSupportsTiles(false);
        srcClip->setIsMask(false);

        OFX::ClipDescriptor* dstClip = p_Desc.defineClip(kOfxImageEffectOutputClipName);
        dstClip->addSupportedComponent(OFX::ePixelComponentRGBA);
        dstClip->setSupportsTiles(false);

        OFX::PageParamDescriptor* page = p_Desc.definePageParam("Controls");

        auto addStr = [&](const char* name, const char* label, const char* def) {
            auto* p = p_Desc.defineStringParam(name);
            p->setLabels(label, label, label);
            p->setDefault(def);
            page->addChild(*p);
        };
        auto addDbl = [&](const char* name, const char* label, double def, double mn, double mx) {
            auto* p = p_Desc.defineDoubleParam(name);
            p->setLabels(label, label, label);
            p->setDefault(def);
            p->setRange(mn, mx);
            p->setDisplayRange(mn, mx);
            page->addChild(*p);
        };
        auto addBool = [&](const char* name, const char* label, bool def) {
            auto* p = p_Desc.defineBooleanParam(name);
            p->setLabels(label, label, label);
            p->setDefault(def);
            page->addChild(*p);
        };

        addStr("TweetURL", "Tweet URL / ID", "");
        addStr("PostsDir", "Posts Folder", "");
        addStr("FontsDir", "Fonts Folder", "");

        addDbl("BoxWidth", "Box Width (px)", 1360.0, 360.0, 1900.0);
        addDbl("TextSize", "Text Size (px)", 40.0, 18.0, 80.0);
        addDbl("MaxHeight", "Max Height (px)", 846.0, 180.0, 1060.0);
        addDbl("PosX", "Position X (px)", 0.0, -960.0, 960.0);
        addDbl("PosY", "Position Y (px)", -90.0, -540.0, 540.0);
        addDbl("Corners", "Corner Radius (px)", 18.0, 0.0, 48.0);
        addDbl("Scroll", "Scroll (0-1)", 0.0, 0.0, 1.0);
        addStr("HighlightPhrase", "Highlight Phrase", "");
        addDbl("HighlightProgress", "Highlight Wipe (0-1)", 1.0, 0.0, 1.0);
        auto* ha = p_Desc.defineChoiceParam("HighlightAccent");
        ha->setLabels("Highlight Colour", "Highlight Colour", "Highlight Colour");
        ha->appendOption("Electric Lime");
        ha->appendOption("Amber Yellow");
        ha->appendOption("Soft Blue");
        ha->appendOption("Coral");
        ha->setDefault(0);
        page->addChild(*ha);

        addBool("IncludeQuote", "Show Quoted Tweet", true);
        addBool("IncludePicture", "Show Picture", true);
        addBool("IncludeNote", "Show Community Note", true);
        addBool("ShowViews", "Show Views & Metrics", true);

        auto* bg = p_Desc.defineChoiceParam("Backdrop");
        bg->setLabels("Backdrop", "Backdrop", "Backdrop");
        bg->appendOption("Clear (Transparent)");
        bg->appendOption("Solid Colour");
        bg->appendOption("Image");
        bg->setDefault(0);
        page->addChild(*bg);

        addStr("BackdropImage", "Backdrop Image", "");

        auto* cs = p_Desc.defineChoiceParam("ColorSpace");
        cs->setLabels("Working Colour Space", "Working Colour Space", "Working Colour Space");
        cs->appendOption("DaVinci Wide Gamut (Linear)");
        cs->appendOption("Rec.709 (Linear)");
        cs->appendOption("sRGB (Direct)");
        cs->setDefault(0);
        page->addChild(*cs);

        addBool("CompositeOverInput", "Composite Over Input Clip", false);
    }

    OFX::ImageEffect* createInstance(OfxImageEffectHandle p_Handle, OFX::ContextEnum) override {
        return new BFTweetEffect(p_Handle);
    }
};

} // namespace

extern void BFRegisterDesignSystemPlugins(OFX::PluginFactoryArray& arr);

void OFX::Plugin::getPluginIDs(OFX::PluginFactoryArray& p_FactoryArray) {
    static BFTweetFactory factory;
    p_FactoryArray.push_back(&factory);
    BFRegisterDesignSystemPlugins(p_FactoryArray);
}

// Native OpenFX Metal plugins for the remaining Bloodshot design-system primitives:
//   com.bloodshotfusion.BFPicture  ("BF Bloodshot Picture")
//   com.bloodshotfusion.BFChart    ("BF Bloodshot Chart")
//   com.bloodshotfusion.BFPassage  ("BF Bloodshot Passage")
//   com.bloodshotfusion.BFSpeaker  ("BF Bloodshot Speaker")
//   com.bloodshotfusion.BFNote     ("BF Bloodshot Note")
// Registered in the same bundle alongside com.bloodshotfusion.BFTweet, sharing the same
// libbf_tweet.dylib, Metal DWG composite kernel, and serialized upload buffer.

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

extern "C" uint8_t* BFTweetAcquireMetalUploadBuffer(void* p_CmdQ, size_t byteLen, void** outMtlBuf);
extern "C" void BFTweetRunMetalComposite(
    void* p_CmdQ, int p_Width, int p_Height, int p_ColorSpace, int p_CompositeOver,
    const float* p_Input, void* p_BgraMtlBuf, float* p_Output);

extern std::mutex g_BFMetalDispatchMutex;

namespace {

using FnGraphicOpen = uint64_t (*)(const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, uint32_t, uint32_t);
using FnGraphicRender = int32_t (*)(uint64_t, const uint8_t*, size_t, uint8_t*, size_t);
using FnGraphicClose = int32_t (*)(uint64_t);
using FnThreadEnter = int32_t (*)();

struct GraphicLib {
    void* dl = nullptr;
    FnGraphicOpen open = nullptr;
    FnGraphicRender render = nullptr;
    FnGraphicClose close = nullptr;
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
            auto fOpen = reinterpret_cast<FnGraphicOpen>(dlsym(h, "bf_graphic_open"));
            auto fRender = reinterpret_cast<FnGraphicRender>(dlsym(h, "bf_graphic_render"));
            auto fClose = reinterpret_cast<FnGraphicClose>(dlsym(h, "bf_graphic_close"));
            auto fEnter = reinterpret_cast<FnThreadEnter>(dlsym(h, "blood_thread_enter"));
            if (fOpen && fRender && fClose) {
                dl = h; open = fOpen; render = fRender; close = fClose; thread_enter = fEnter;
                return true;
            }
            dlclose(h);
        }
        return false;
    }
};

struct GSession {
    uint64_t handle = 0;
    std::string frameKey;
    std::vector<uint8_t> bgra;
    uint64_t lastUsed = 0;
};

struct GraphicCache {
    std::mutex mu;
    GraphicLib lib;
    std::unordered_map<std::string, GSession> sessions;
    uint64_t clock = 0;
    static constexpr size_t kMaxSessions = 12;

    bool renderInto(
        const std::string& kind,
        const std::string& assetPath,
        const std::string& fontsDir,
        const std::string& controls,
        int w, int h,
        uint8_t* dstBgra)
    {
        std::lock_guard<std::mutex> lock(mu);
        if (!lib.ensureLoaded()) return false;
        if (lib.thread_enter) lib.thread_enter();

        const size_t need = static_cast<size_t>(w) * static_cast<size_t>(h) * 4;
        std::string sKey = kind + "|" + assetPath + "|" + fontsDir + "|" + std::to_string(w) + "x" + std::to_string(h);
        auto it = sessions.find(sKey);
        if (it == sessions.end()) {
            if (sessions.size() >= kMaxSessions) {
                auto victim = sessions.begin();
                for (auto cur = sessions.begin(); cur != sessions.end(); ++cur) {
                    if (cur->second.lastUsed < victim->second.lastUsed) victim = cur;
                }
                if (victim->second.handle != 0) lib.close(victim->second.handle);
                sessions.erase(victim);
            }
            uint64_t hnd = lib.open(
                reinterpret_cast<const uint8_t*>(kind.data()), kind.size(),
                reinterpret_cast<const uint8_t*>(assetPath.data()), assetPath.size(),
                reinterpret_cast<const uint8_t*>(fontsDir.data()), fontsDir.size(),
                static_cast<uint32_t>(w), static_cast<uint32_t>(h));
            if (hnd == 0) return false;
            GSession entry;
            entry.handle = hnd;
            entry.bgra.assign(need, 0);
            entry.lastUsed = ++clock;
            it = sessions.emplace(sKey, std::move(entry)).first;
        }
        GSession& entry = it->second;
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
        }
        if (dstBgra) std::memcpy(dstBgra, entry.bgra.data(), need);
        return true;
    }

    ~GraphicCache() {
        std::lock_guard<std::mutex> lock(mu);
        for (auto& kv : sessions) {
            if (kv.second.handle != 0 && lib.close) lib.close(kv.second.handle);
        }
        sessions.clear();
    }
};

static GraphicCache g_GraphicCache;

struct GraphicRenderParams {
    std::string kind;
    std::string assetPath;
    std::string fontsDir;
    std::string controls;
    int colorSpace = 0;
    int compositeOver = 0;
};

static std::string sanitizeLineVal(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
        if (c == '\r') continue;
        if (c == '\n') out += "\\n";
        else out += c;
    }
    return out;
}

class BFGraphicProcessor : public OFX::ImageProcessor {
public:
    explicit BFGraphicProcessor(OFX::ImageEffect& inst) : OFX::ImageProcessor(inst), _srcImg(nullptr) {}
    void setSrcImg(OFX::Image* src) { _srcImg = src; }
    void setParams(const GraphicRenderParams& p) { _p = p; }

    void processImagesMetal() override {
        const OfxRectI& b = _dstImg->getBounds();
        const int w = b.x2 - b.x1;
        const int h = b.y2 - b.y1;
        if (w <= 0 || h <= 0) return;

        std::lock_guard<std::mutex> lock(g_BFMetalDispatchMutex);
        const size_t byteLen = static_cast<size_t>(w) * static_cast<size_t>(h) * 4;
        void* mtlBuf = nullptr;
        uint8_t* uploadPtr = BFTweetAcquireMetalUploadBuffer(_pMetalCmdQ, byteLen, &mtlBuf);
        if (!uploadPtr || !mtlBuf) return;

        if (!g_GraphicCache.renderInto(_p.kind, _p.assetPath, _p.fontsDir, _p.controls, w, h, uploadPtr)) {
            std::memset(uploadPtr, 0, byteLen);
        }
        const float* input = _srcImg ? static_cast<const float*>(_srcImg->getPixelData()) : nullptr;
        float* output = static_cast<float*>(_dstImg->getPixelData());
        BFTweetRunMetalComposite(
            _pMetalCmdQ, w, h, _p.colorSpace, (input && _p.compositeOver) ? 1 : 0,
            input ? input : output, mtlBuf, output);
    }

    void multiThreadProcessImages(OfxRectI win) override {
        const OfxRectI& b = _dstImg->getBounds();
        const int w = b.x2 - b.x1;
        const int h = b.y2 - b.y1;
        if (w <= 0 || h <= 0) return;
        std::vector<uint8_t> bgra(static_cast<size_t>(w) * static_cast<size_t>(h) * 4, 0);
        g_GraphicCache.renderInto(_p.kind, _p.assetPath, _p.fontsDir, _p.controls, w, h, bgra.data());
        for (int y = win.y1; y < win.y2; ++y) {
            float* dst = static_cast<float*>(_dstImg->getPixelAddress(win.x1, y));
            const int sy = (h - 1) - (y - b.y1);
            for (int x = win.x1; x < win.x2; ++x) {
                const uint8_t* p = &bgra[(sy * w + (x - b.x1)) * 4];
                dst[0] = p[2] / 255.0f; dst[1] = p[1] / 255.0f; dst[2] = p[0] / 255.0f; dst[3] = p[3] / 255.0f;
                dst += 4;
            }
        }
    }

private:
    OFX::Image* _srcImg;
    GraphicRenderParams _p;
};

static void setupCommonDesc(OFX::ImageEffectDescriptor& d, const char* name, const char* desc) {
    d.setLabels(name, name, name);
    d.setPluginGrouping("Bloodshot Fusion");
    d.setPluginDescription(desc);
    d.addSupportedContext(OFX::eContextFilter);
    d.addSupportedContext(OFX::eContextGeneral);
    d.addSupportedBitDepth(OFX::eBitDepthFloat);
    d.setSingleInstance(false);
    d.setHostFrameThreading(false);
    d.setSupportsMultiResolution(false);
    d.setSupportsTiles(false);
    d.setTemporalClipAccess(false);
    d.setRenderTwiceAlways(false);
    d.setSupportsMultipleClipPARs(false);
#ifdef __APPLE__
    d.setSupportsMetalRender(true);
#endif
}

static OFX::PageParamDescriptor* setupCommonClipsAndPage(OFX::ImageEffectDescriptor& d) {
    auto* src = d.defineClip(kOfxImageEffectSimpleSourceClipName);
    src->addSupportedComponent(OFX::ePixelComponentRGBA);
    src->setTemporalClipAccess(false);
    src->setSupportsTiles(false);
    src->setIsMask(false);
    auto* dst = d.defineClip(kOfxImageEffectOutputClipName);
    dst->addSupportedComponent(OFX::ePixelComponentRGBA);
    dst->setSupportsTiles(false);
    return d.definePageParam("Controls");
}

static void addStr(OFX::ImageEffectDescriptor& d, OFX::PageParamDescriptor* pg, const char* n, const char* lbl, const char* def) {
    auto* p = d.defineStringParam(n); p->setLabels(lbl, lbl, lbl); p->setDefault(def); pg->addChild(*p);
}
static void addDbl(OFX::ImageEffectDescriptor& d, OFX::PageParamDescriptor* pg, const char* n, const char* lbl, double def, double mn, double mx) {
    auto* p = d.defineDoubleParam(n); p->setLabels(lbl, lbl, lbl); p->setDefault(def); p->setRange(mn, mx); p->setDisplayRange(mn, mx); pg->addChild(*p);
}
static void addBool(OFX::ImageEffectDescriptor& d, OFX::PageParamDescriptor* pg, const char* n, const char* lbl, bool def) {
    auto* p = d.defineBooleanParam(n); p->setLabels(lbl, lbl, lbl); p->setDefault(def); pg->addChild(*p);
}
static void addThemeChoice(OFX::ImageEffectDescriptor& d, OFX::PageParamDescriptor* pg, int def) {
    auto* p = d.defineChoiceParam("Theme"); p->setLabels("Theme", "Theme", "Theme");
    p->appendOption("White Paper"); p->appendOption("Editorial Cream"); p->appendOption("Dark Slate"); p->appendOption("Electric Lime"); p->appendOption("Cobalt Blue");
    p->setDefault(def); pg->addChild(*p);
}
static void addAccentChoice(OFX::ImageEffectDescriptor& d, OFX::PageParamDescriptor* pg, int def) {
    auto* p = d.defineChoiceParam("Accent"); p->setLabels("Accent", "Accent", "Accent");
    p->appendOption("Cobalt Blue"); p->appendOption("Electric Lime"); p->appendOption("Coral Red");
    p->setDefault(def); pg->addChild(*p);
}
static void addOutputParams(OFX::ImageEffectDescriptor& d, OFX::PageParamDescriptor* pg) {
    auto* cs = d.defineChoiceParam("ColorSpace"); cs->setLabels("Working Colour Space", "Working Colour Space", "Working Colour Space");
    cs->appendOption("DaVinci Wide Gamut (Linear)"); cs->appendOption("Rec.709 (Linear)"); cs->appendOption("sRGB (Direct)");
    cs->setDefault(0); pg->addChild(*cs);
    addBool(d, pg, "CompositeOverInput", "Composite Over Input Clip", false);
}

// ============================================================
// 1. BF Picture
// ============================================================
class BFPictureEffect : public OFX::ImageEffect {
public:
    explicit BFPictureEffect(OfxImageEffectHandle h) : OFX::ImageEffect(h) {
        _dst = fetchClip(kOfxImageEffectOutputClipName); _src = fetchClip(kOfxImageEffectSimpleSourceClipName);
        _img = fetchStringParam("ImagePath"); _fonts = fetchStringParam("FontsDir");
        _bw = fetchDoubleParam("BoxWidth"); _mh = fetchDoubleParam("MaxHeight");
        _px = fetchDoubleParam("PosX"); _py = fetchDoubleParam("PosY"); _corners = fetchDoubleParam("Corners");
        _zoom = fetchDoubleParam("Zoom"); _panX = fetchDoubleParam("PanX"); _panY = fetchDoubleParam("PanY");
        _title = fetchStringParam("Title"); _credit = fetchStringParam("Credit"); _theme = fetchChoiceParam("Theme");
        _hlOn = fetchBooleanParam("HighlightOn"); _hlStyle = fetchChoiceParam("HighlightStyle");
        _tx = fetchDoubleParam("TargetX"); _ty = fetchDoubleParam("TargetY"); _tw = fetchDoubleParam("TargetW"); _th = fetchDoubleParam("TargetH");
        _hlLbl = fetchStringParam("HighlightLabel"); _hlProg = fetchDoubleParam("HighlightProgress"); _accent = fetchChoiceParam("Accent");
        _cs = fetchChoiceParam("ColorSpace"); _over = fetchBooleanParam("CompositeOverInput");
    }
    void render(const OFX::RenderArguments& a) override {
        BFGraphicProcessor proc(*this);
        std::unique_ptr<OFX::Image> dst(_dst->fetchImage(a.time));
        std::unique_ptr<OFX::Image> src(_src ? _src->fetchImage(a.time) : nullptr);
        GraphicRenderParams gp; gp.kind = "picture";
        _img->getValueAtTime(a.time, gp.assetPath); _fonts->getValueAtTime(a.time, gp.fontsDir);
        std::string title, credit, hlLbl; int theme = 0, hlStyle = 0, accent = 2;
        _title->getValueAtTime(a.time, title); _credit->getValueAtTime(a.time, credit); _hlLbl->getValueAtTime(a.time, hlLbl);
        _theme->getValueAtTime(a.time, theme); _hlStyle->getValueAtTime(a.time, hlStyle); _accent->getValueAtTime(a.time, accent);
        _cs->getValueAtTime(a.time, gp.colorSpace); gp.compositeOver = _over->getValueAtTime(a.time) ? 1 : 0;
        std::ostringstream ss; ss.precision(6);
        ss << "image_path=" << gp.assetPath << "\nbox_width=" << _bw->getValueAtTime(a.time) << "\nmax_height=" << _mh->getValueAtTime(a.time)
           << "\npos_x=" << _px->getValueAtTime(a.time) << "\npos_y=" << _py->getValueAtTime(a.time) << "\ncorners=" << _corners->getValueAtTime(a.time)
           << "\nzoom=" << _zoom->getValueAtTime(a.time) << "\npan_x=" << _panX->getValueAtTime(a.time) << "\npan_y=" << _panY->getValueAtTime(a.time)
           << "\ntitle=" << sanitizeLineVal(title) << "\ncredit=" << sanitizeLineVal(credit) << "\ntheme=" << theme
           << "\nhighlight_on=" << (_hlOn->getValueAtTime(a.time) ? "true" : "false") << "\nhighlight_style=" << hlStyle
           << "\ntarget_x=" << _tx->getValueAtTime(a.time) << "\ntarget_y=" << _ty->getValueAtTime(a.time)
           << "\ntarget_w=" << _tw->getValueAtTime(a.time) << "\ntarget_h=" << _th->getValueAtTime(a.time)
           << "\nhighlight_label=" << sanitizeLineVal(hlLbl) << "\nhighlight_progress=" << _hlProg->getValueAtTime(a.time) << "\naccent=" << accent << "\n";
        gp.controls = ss.str();
        proc.setDstImg(dst.get()); proc.setSrcImg(src.get()); proc.setGPURenderArgs(a); proc.setRenderWindow(a.renderWindow); proc.setParams(gp); proc.process();
    }
private:
    OFX::Clip *_dst, *_src; OFX::StringParam *_img, *_fonts, *_title, *_credit, *_hlLbl;
    OFX::DoubleParam *_bw, *_mh, *_px, *_py, *_corners, *_zoom, *_panX, *_panY, *_tx, *_ty, *_tw, *_th, *_hlProg;
    OFX::BooleanParam *_hlOn, *_over; OFX::ChoiceParam *_theme, *_hlStyle, *_accent, *_cs;
};

class BFPictureFactory : public OFX::PluginFactoryHelper<BFPictureFactory> {
public:
    BFPictureFactory() : OFX::PluginFactoryHelper<BFPictureFactory>("com.bloodshotfusion.BFPicture", 1, 0) {}
    void describe(OFX::ImageEffectDescriptor& d) override { setupCommonDesc(d, "BF Bloodshot Picture", "Native Bloodshot picture/screenshot card with Lanczos5 mipmaps, pan/zoom, and image-locked highlights"); }
    void describeInContext(OFX::ImageEffectDescriptor& d, OFX::ContextEnum) override {
        auto* pg = setupCommonClipsAndPage(d);
        addStr(d, pg, "ImagePath", "Image Path", ""); addStr(d, pg, "FontsDir", "Fonts Folder", "");
        addDbl(d, pg, "BoxWidth", "Box Width (px)", 1360, 320, 1920); addDbl(d, pg, "MaxHeight", "Max Height (px)", 846, 180, 1080);
        addDbl(d, pg, "PosX", "Position X (px)", 0, -960, 960); addDbl(d, pg, "PosY", "Position Y (px)", -90, -540, 540);
        addDbl(d, pg, "Corners", "Corner Radius (px)", 18, 0, 48);
        addDbl(d, pg, "Zoom", "Zoom", 1.0, 1.0, 5.0); addDbl(d, pg, "PanX", "Pan X (0-1)", 0.5, 0.0, 1.0); addDbl(d, pg, "PanY", "Pan Y (0-1)", 0.5, 0.0, 1.0);
        addStr(d, pg, "Title", "Title", ""); addStr(d, pg, "Credit", "Credit", ""); addThemeChoice(d, pg, 0);
        addBool(d, pg, "HighlightOn", "Show Highlight", false);
        auto* hs = d.defineChoiceParam("HighlightStyle"); hs->setLabels("Highlight Style", "Highlight Style", "Highlight Style");
        hs->appendOption("Rounded Box"); hs->appendOption("Ring / Pill"); hs->appendOption("Dim Spotlight"); hs->setDefault(0); pg->addChild(*hs);
        addDbl(d, pg, "TargetX", "Target X (0-1)", 0.5, 0.0, 1.0); addDbl(d, pg, "TargetY", "Target Y (0-1)", 0.5, 0.0, 1.0);
        addDbl(d, pg, "TargetW", "Target Width (0-1)", 0.24, 0.02, 1.0); addDbl(d, pg, "TargetH", "Target Height (0-1)", 0.16, 0.02, 1.0);
        addStr(d, pg, "HighlightLabel", "Highlight Label", ""); addDbl(d, pg, "HighlightProgress", "Highlight Reveal (0-1)", 1.0, 0.0, 1.0);
        addAccentChoice(d, pg, 2); addOutputParams(d, pg);
    }
    OFX::ImageEffect* createInstance(OfxImageEffectHandle h, OFX::ContextEnum) override { return new BFPictureEffect(h); }
};

// ============================================================
// 2. BF Chart
// ============================================================
class BFChartEffect : public OFX::ImageEffect {
public:
    explicit BFChartEffect(OfxImageEffectHandle h) : OFX::ImageEffect(h) {
        _dst = fetchClip(kOfxImageEffectOutputClipName); _src = fetchClip(kOfxImageEffectSimpleSourceClipName);
        _fonts = fetchStringParam("FontsDir"); _title = fetchStringParam("Title"); _sub = fetchStringParam("Subtitle");
        _unit = fetchStringParam("Unit"); _data = fetchStringParam("DataSpec"); _orient = fetchChoiceParam("Orientation");
        _bw = fetchDoubleParam("BoxWidth"); _mh = fetchDoubleParam("MaxHeight");
        _px = fetchDoubleParam("PosX"); _py = fetchDoubleParam("PosY"); _corners = fetchDoubleParam("Corners");
        _rev = fetchDoubleParam("Reveal"); _foc = fetchDoubleParam("Focus"); _theme = fetchChoiceParam("Theme"); _acc = fetchChoiceParam("Accent");
        _cs = fetchChoiceParam("ColorSpace"); _over = fetchBooleanParam("CompositeOverInput");
    }
    void render(const OFX::RenderArguments& a) override {
        BFGraphicProcessor proc(*this);
        std::unique_ptr<OFX::Image> dst(_dst->fetchImage(a.time));
        std::unique_ptr<OFX::Image> src(_src ? _src->fetchImage(a.time) : nullptr);
        GraphicRenderParams gp; gp.kind = "chart";
        _fonts->getValueAtTime(a.time, gp.fontsDir);
        std::string title, sub, unit, data; int orient = 0, theme = 1, acc = 0;
        _title->getValueAtTime(a.time, title); _sub->getValueAtTime(a.time, sub); _unit->getValueAtTime(a.time, unit); _data->getValueAtTime(a.time, data);
        _orient->getValueAtTime(a.time, orient); _theme->getValueAtTime(a.time, theme); _acc->getValueAtTime(a.time, acc);
        _cs->getValueAtTime(a.time, gp.colorSpace); gp.compositeOver = _over->getValueAtTime(a.time) ? 1 : 0;
        std::ostringstream ss; ss.precision(6);
        ss << "title=" << sanitizeLineVal(title) << "\nsubtitle=" << sanitizeLineVal(sub) << "\nunit=" << sanitizeLineVal(unit)
           << "\ndata_spec=" << sanitizeLineVal(data) << "\norientation=" << orient
           << "\nbox_width=" << _bw->getValueAtTime(a.time) << "\nmax_height=" << _mh->getValueAtTime(a.time)
           << "\npos_x=" << _px->getValueAtTime(a.time) << "\npos_y=" << _py->getValueAtTime(a.time) << "\ncorners=" << _corners->getValueAtTime(a.time)
           << "\nreveal=" << _rev->getValueAtTime(a.time) << "\nfocus=" << _foc->getValueAtTime(a.time) << "\ntheme=" << theme << "\naccent=" << acc << "\n";
        gp.controls = ss.str();
        proc.setDstImg(dst.get()); proc.setSrcImg(src.get()); proc.setGPURenderArgs(a); proc.setRenderWindow(a.renderWindow); proc.setParams(gp); proc.process();
    }
private:
    OFX::Clip *_dst, *_src; OFX::StringParam *_fonts, *_title, *_sub, *_unit, *_data;
    OFX::DoubleParam *_bw, *_mh, *_px, *_py, *_corners, *_rev, *_foc; OFX::ChoiceParam *_orient, *_theme, *_acc, *_cs; OFX::BooleanParam *_over;
};

class BFChartFactory : public OFX::PluginFactoryHelper<BFChartFactory> {
public:
    BFChartFactory() : OFX::PluginFactoryHelper<BFChartFactory>("com.bloodshotfusion.BFChart", 1, 0) {}
    void describe(OFX::ImageEffectDescriptor& d) override { setupCommonDesc(d, "BF Bloodshot Chart", "Native Bloodshot animated data chart with focus dimming and bar-locked verdicts"); }
    void describeInContext(OFX::ImageEffectDescriptor& d, OFX::ContextEnum) override {
        auto* pg = setupCommonClipsAndPage(d);
        addStr(d, pg, "FontsDir", "Fonts Folder", ""); addStr(d, pg, "Title", "Title", "Benchmark"); addStr(d, pg, "Subtitle", "Subtitle", "");
        addStr(d, pg, "Unit", "Unit", ""); addStr(d, pg, "DataSpec", "Data (Label:Val[:focus][:Tag];...)", "Alpha:42;Beta:68;Gamma:94:focus:Fastest;Delta:57");
        auto* o = d.defineChoiceParam("Orientation"); o->setLabels("Orientation", "Orientation", "Orientation"); o->appendOption("Horizontal Bars"); o->appendOption("Vertical Columns"); o->setDefault(0); pg->addChild(*o);
        addDbl(d, pg, "BoxWidth", "Box Width (px)", 1360, 480, 1840); addDbl(d, pg, "MaxHeight", "Max Height (px)", 846, 320, 1020);
        addDbl(d, pg, "PosX", "Position X (px)", 0, -960, 960); addDbl(d, pg, "PosY", "Position Y (px)", -90, -540, 540);
        addDbl(d, pg, "Corners", "Corner Radius (px)", 18, 0, 48);
        addDbl(d, pg, "Reveal", "Reveal (0-1)", 1.0, 0.0, 1.0); addDbl(d, pg, "Focus", "Focus (0-1)", 0.0, 0.0, 1.0);
        addThemeChoice(d, pg, 1); addAccentChoice(d, pg, 0); addOutputParams(d, pg);
    }
    OFX::ImageEffect* createInstance(OfxImageEffectHandle h, OFX::ContextEnum) override { return new BFChartEffect(h); }
};

// ============================================================
// 3. BF Passage
// ============================================================
class BFPassageEffect : public OFX::ImageEffect {
public:
    explicit BFPassageEffect(OfxImageEffectHandle h) : OFX::ImageEffect(h) {
        _dst = fetchClip(kOfxImageEffectOutputClipName); _src = fetchClip(kOfxImageEffectSimpleSourceClipName);
        _fonts = fetchStringParam("FontsDir"); _quote = fetchStringParam("QuoteText"); _srcTitle = fetchStringParam("SourceTitle");
        _author = fetchStringParam("Author"); _hl = fetchStringParam("HighlightPhrase"); _hlProg = fetchDoubleParam("HighlightProgress");
        _bw = fetchDoubleParam("BoxWidth"); _ts = fetchDoubleParam("TextSize"); _mh = fetchDoubleParam("MaxHeight");
        _px = fetchDoubleParam("PosX"); _py = fetchDoubleParam("PosY"); _corners = fetchDoubleParam("Corners");
        _scroll = fetchDoubleParam("Scroll"); _theme = fetchChoiceParam("Theme");
        _cs = fetchChoiceParam("ColorSpace"); _over = fetchBooleanParam("CompositeOverInput");
    }
    void render(const OFX::RenderArguments& a) override {
        BFGraphicProcessor proc(*this);
        std::unique_ptr<OFX::Image> dst(_dst->fetchImage(a.time));
        std::unique_ptr<OFX::Image> src(_src ? _src->fetchImage(a.time) : nullptr);
        GraphicRenderParams gp; gp.kind = "passage";
        _fonts->getValueAtTime(a.time, gp.fontsDir);
        std::string quote, srcTitle, author, hl; int theme = 1;
        _quote->getValueAtTime(a.time, quote); _srcTitle->getValueAtTime(a.time, srcTitle); _author->getValueAtTime(a.time, author); _hl->getValueAtTime(a.time, hl);
        _theme->getValueAtTime(a.time, theme); _cs->getValueAtTime(a.time, gp.colorSpace); gp.compositeOver = _over->getValueAtTime(a.time) ? 1 : 0;
        const double sc = _scroll->getValueAtTime(a.time);
        const double scVel = _scroll->getValueAtTime(a.time + 0.5) - _scroll->getValueAtTime(a.time - 0.5);
        std::ostringstream ss; ss.precision(6);
        ss << "quote_text=" << sanitizeLineVal(quote) << "\nsource_title=" << sanitizeLineVal(srcTitle) << "\nauthor=" << sanitizeLineVal(author)
           << "\nhighlight_phrase=" << sanitizeLineVal(hl) << "\nhighlight_progress=" << _hlProg->getValueAtTime(a.time)
           << "\nbox_width=" << _bw->getValueAtTime(a.time) << "\ntext_size=" << _ts->getValueAtTime(a.time) << "\nmax_height=" << _mh->getValueAtTime(a.time)
           << "\npos_x=" << _px->getValueAtTime(a.time) << "\npos_y=" << _py->getValueAtTime(a.time) << "\ncorners=" << _corners->getValueAtTime(a.time)
           << "\nscroll=" << sc << "\nscroll_vel=" << scVel << "\ntheme=" << theme << "\n";
        gp.controls = ss.str();
        proc.setDstImg(dst.get()); proc.setSrcImg(src.get()); proc.setGPURenderArgs(a); proc.setRenderWindow(a.renderWindow); proc.setParams(gp); proc.process();
    }
private:
    OFX::Clip *_dst, *_src; OFX::StringParam *_fonts, *_quote, *_srcTitle, *_author, *_hl;
    OFX::DoubleParam *_hlProg, *_bw, *_ts, *_mh, *_px, *_py, *_corners, *_scroll; OFX::ChoiceParam *_theme, *_cs; OFX::BooleanParam *_over;
};

class BFPassageFactory : public OFX::PluginFactoryHelper<BFPassageFactory> {
public:
    BFPassageFactory() : OFX::PluginFactoryHelper<BFPassageFactory>("com.bloodshotfusion.BFPassage", 1, 0) {}
    void describe(OFX::ImageEffectDescriptor& d) override { setupCommonDesc(d, "BF Bloodshot Passage", "Native Bloodshot typographic passage card with live reflow and phrase highlighter"); }
    void describeInContext(OFX::ImageEffectDescriptor& d, OFX::ContextEnum) override {
        auto* pg = setupCommonClipsAndPage(d);
        addStr(d, pg, "FontsDir", "Fonts Folder", ""); addStr(d, pg, "QuoteText", "Passage Text", "");
        addStr(d, pg, "SourceTitle", "Source", ""); addStr(d, pg, "Author", "Author", "");
        addStr(d, pg, "HighlightPhrase", "Highlight Phrase", ""); addDbl(d, pg, "HighlightProgress", "Highlight Wipe (0-1)", 1.0, 0.0, 1.0);
        addDbl(d, pg, "BoxWidth", "Box Width (px)", 1360, 420, 1840); addDbl(d, pg, "TextSize", "Text Size (px)", 42, 22, 76);
        addDbl(d, pg, "MaxHeight", "Max Height (px)", 846, 220, 1020);
        addDbl(d, pg, "PosX", "Position X (px)", 0, -960, 960); addDbl(d, pg, "PosY", "Position Y (px)", -90, -540, 540);
        addDbl(d, pg, "Corners", "Corner Radius (px)", 18, 0, 48); addDbl(d, pg, "Scroll", "Scroll (0-1)", 0.0, 0.0, 1.0);
        addThemeChoice(d, pg, 1); addOutputParams(d, pg);
    }
    OFX::ImageEffect* createInstance(OfxImageEffectHandle h, OFX::ContextEnum) override { return new BFPassageEffect(h); }
};

// ============================================================
// 4. BF Speaker
// ============================================================
class BFSpeakerEffect : public OFX::ImageEffect {
public:
    explicit BFSpeakerEffect(OfxImageEffectHandle h) : OFX::ImageEffect(h) {
        _dst = fetchClip(kOfxImageEffectOutputClipName); _src = fetchClip(kOfxImageEffectSimpleSourceClipName);
        _fonts = fetchStringParam("FontsDir"); _name = fetchStringParam("Name"); _handle = fetchStringParam("Handle");
        _badge = fetchStringParam("BadgeImage");
        _side = fetchChoiceParam("Side"); _px = fetchDoubleParam("PosX"); _py = fetchDoubleParam("PosY");
        _ts = fetchDoubleParam("TextSize"); _corners = fetchDoubleParam("Corners"); _tilt = fetchDoubleParam("TiltDeg");
        _theme = fetchChoiceParam("Theme");
        _prog = fetchDoubleParam("Progress"); _cs = fetchChoiceParam("ColorSpace"); _over = fetchBooleanParam("CompositeOverInput");
    }
    void render(const OFX::RenderArguments& a) override {
        BFGraphicProcessor proc(*this);
        std::unique_ptr<OFX::Image> dst(_dst->fetchImage(a.time));
        std::unique_ptr<OFX::Image> src(_src ? _src->fetchImage(a.time) : nullptr);
        GraphicRenderParams gp; gp.kind = "speaker";
        _fonts->getValueAtTime(a.time, gp.fontsDir);
        _badge->getValueAtTime(a.time, gp.assetPath);
        std::string name, handle; int side = 0, theme = 1;
        _name->getValueAtTime(a.time, name); _handle->getValueAtTime(a.time, handle);
        _side->getValueAtTime(a.time, side); _theme->getValueAtTime(a.time, theme);
        _cs->getValueAtTime(a.time, gp.colorSpace); gp.compositeOver = _over->getValueAtTime(a.time) ? 1 : 0;
        std::ostringstream ss; ss.precision(6);
        ss << "name=" << sanitizeLineVal(name) << "\nhandle=" << sanitizeLineVal(handle)
           << "\nbadge_image=" << sanitizeLineVal(gp.assetPath) << "\nside=" << side
           << "\npos_x=" << _px->getValueAtTime(a.time) << "\npos_y=" << _py->getValueAtTime(a.time)
           << "\ntext_size=" << _ts->getValueAtTime(a.time) << "\ncorners=" << _corners->getValueAtTime(a.time)
           << "\ntilt_deg=" << _tilt->getValueAtTime(a.time)
           << "\ntheme=" << theme << "\nprogress=" << _prog->getValueAtTime(a.time) << "\n";
        gp.controls = ss.str();
        proc.setDstImg(dst.get()); proc.setSrcImg(src.get()); proc.setGPURenderArgs(a); proc.setRenderWindow(a.renderWindow); proc.setParams(gp); proc.process();
    }
private:
    OFX::Clip *_dst, *_src; OFX::StringParam *_fonts, *_name, *_handle, *_badge;
    OFX::DoubleParam *_px, *_py, *_ts, *_corners, *_tilt, *_prog; OFX::ChoiceParam *_side, *_theme, *_cs; OFX::BooleanParam *_over;
};

class BFSpeakerFactory : public OFX::PluginFactoryHelper<BFSpeakerFactory> {
public:
    BFSpeakerFactory() : OFX::PluginFactoryHelper<BFSpeakerFactory>("com.bloodshotfusion.BFSpeaker", 1, 0) {}
    void describe(OFX::ImageEffectDescriptor& d) override { setupCommonDesc(d, "BF Bloodshot Speaker", "Native Bloodshot lower-third speaker badge"); }
    void describeInContext(OFX::ImageEffectDescriptor& d, OFX::ContextEnum) override {
        auto* pg = setupCommonClipsAndPage(d);
        addStr(d, pg, "FontsDir", "Fonts Folder", ""); addStr(d, pg, "Name", "Name", "Speaker"); addStr(d, pg, "Handle", "Handle / Role", "@handle");
        addStr(d, pg, "BadgeImage", "Sticker Badge PNG", "");
        auto* s = d.defineChoiceParam("Side"); s->setLabels("Anchor Side", "Anchor Side", "Anchor Side"); s->appendOption("Left"); s->appendOption("Right"); s->setDefault(0); pg->addChild(*s);
        addDbl(d, pg, "PosX", "Position X (px)", -680, -920, 920); addDbl(d, pg, "PosY", "Position Y (px)", 340, -500, 500);
        addDbl(d, pg, "TextSize", "Text Size (px)", 40, 20, 96); addDbl(d, pg, "Corners", "Corner Radius (px)", 16, 0, 40);
        addDbl(d, pg, "TiltDeg", "Tilt Angle (deg)", 0, -15, 15);
        addThemeChoice(d, pg, 1); addDbl(d, pg, "Progress", "Reveal (0-1)", 1.0, 0.0, 1.0); addOutputParams(d, pg);
    }
    OFX::ImageEffect* createInstance(OfxImageEffectHandle h, OFX::ContextEnum) override { return new BFSpeakerEffect(h); }
};

// ============================================================
// 5. BF Note
// ============================================================
class BFNoteEffect : public OFX::ImageEffect {
public:
    explicit BFNoteEffect(OfxImageEffectHandle h) : OFX::ImageEffect(h) {
        _dst = fetchClip(kOfxImageEffectOutputClipName); _src = fetchClip(kOfxImageEffectSimpleSourceClipName);
        _fonts = fetchStringParam("FontsDir"); _text = fetchStringParam("Text"); _sub = fetchStringParam("Subtext");
        _role = fetchChoiceParam("Role"); _px = fetchDoubleParam("PosX"); _py = fetchDoubleParam("PosY");
        _bw = fetchDoubleParam("BoxWidth"); _bh = fetchDoubleParam("BoxHeight"); _ts = fetchDoubleParam("TextSize");
        _corners = fetchDoubleParam("Corners"); _tilt = fetchDoubleParam("TiltDeg");
        _theme = fetchChoiceParam("Theme"); _prog = fetchDoubleParam("Progress");
        _cs = fetchChoiceParam("ColorSpace"); _over = fetchBooleanParam("CompositeOverInput");
    }
    void render(const OFX::RenderArguments& a) override {
        BFGraphicProcessor proc(*this);
        std::unique_ptr<OFX::Image> dst(_dst->fetchImage(a.time));
        std::unique_ptr<OFX::Image> src(_src ? _src->fetchImage(a.time) : nullptr);
        GraphicRenderParams gp; gp.kind = "note";
        _fonts->getValueAtTime(a.time, gp.fontsDir);
        std::string text, sub; int role = 0, theme = 3;
        _text->getValueAtTime(a.time, text); _sub->getValueAtTime(a.time, sub);
        _role->getValueAtTime(a.time, role); _theme->getValueAtTime(a.time, theme);
        _cs->getValueAtTime(a.time, gp.colorSpace); gp.compositeOver = _over->getValueAtTime(a.time) ? 1 : 0;
        std::ostringstream ss; ss.precision(6);
        ss << "text=" << sanitizeLineVal(text) << "\nsubtext=" << sanitizeLineVal(sub) << "\nrole=" << role
           << "\npos_x=" << _px->getValueAtTime(a.time) << "\npos_y=" << _py->getValueAtTime(a.time)
           << "\nbox_width=" << _bw->getValueAtTime(a.time) << "\nbox_height=" << _bh->getValueAtTime(a.time)
           << "\ntext_size=" << _ts->getValueAtTime(a.time) << "\ncorners=" << _corners->getValueAtTime(a.time)
           << "\ntilt_deg=" << _tilt->getValueAtTime(a.time)
           << "\ntheme=" << theme << "\nprogress=" << _prog->getValueAtTime(a.time) << "\n";
        gp.controls = ss.str();
        proc.setDstImg(dst.get()); proc.setSrcImg(src.get()); proc.setGPURenderArgs(a); proc.setRenderWindow(a.renderWindow); proc.setParams(gp); proc.process();
    }
private:
    OFX::Clip *_dst, *_src; OFX::StringParam *_fonts, *_text, *_sub;
    OFX::DoubleParam *_px, *_py, *_bw, *_bh, *_ts, *_corners, *_tilt, *_prog; OFX::ChoiceParam *_role, *_theme, *_cs; OFX::BooleanParam *_over;
};

class BFNoteFactory : public OFX::PluginFactoryHelper<BFNoteFactory> {
public:
    BFNoteFactory() : OFX::PluginFactoryHelper<BFNoteFactory>("com.bloodshotfusion.BFNote", 1, 0) {}
    void describe(OFX::ImageEffectDescriptor& d) override { setupCommonDesc(d, "BF Bloodshot Note", "Native Bloodshot editorial sticker aside, label, camera box, or pill card"); }
    void describeInContext(OFX::ImageEffectDescriptor& d, OFX::ContextEnum) override {
        auto* pg = setupCommonClipsAndPage(d);
        addStr(d, pg, "FontsDir", "Fonts Folder", ""); addStr(d, pg, "Text", "Text", "Key takeaway"); addStr(d, pg, "Subtext", "Subtext", "");
        auto* r = d.defineChoiceParam("Role"); r->setLabels("Role", "Role", "Role");
        r->appendOption("Sticker Aside"); r->appendOption("Sticker Label"); r->appendOption("Camera Highlight Box"); r->appendOption("Solid Pill Card");
        r->setDefault(0); pg->addChild(*r);
        addDbl(d, pg, "PosX", "Position X (px)", 0, -960, 960); addDbl(d, pg, "PosY", "Position Y (px)", -220, -540, 540);
        addDbl(d, pg, "BoxWidth", "Box Width (px)", 520, 80, 1840); addDbl(d, pg, "BoxHeight", "Box Height (px)", 220, 60, 1020);
        addDbl(d, pg, "TextSize", "Text Size (px)", 56, 18, 120); addDbl(d, pg, "Corners", "Corner Radius (px)", 18, 0, 60);
        addDbl(d, pg, "TiltDeg", "Tilt Angle (deg)", -2, -15, 15);
        addThemeChoice(d, pg, 3); addDbl(d, pg, "Progress", "Reveal (0-1)", 1.0, 0.0, 1.0); addOutputParams(d, pg);
    }
    OFX::ImageEffect* createInstance(OfxImageEffectHandle h, OFX::ContextEnum) override { return new BFNoteEffect(h); }
};

} // namespace

void BFRegisterDesignSystemPlugins(OFX::PluginFactoryArray& arr) {
    static BFPictureFactory pic;
    static BFChartFactory chart;
    static BFPassageFactory passage;
    static BFSpeakerFactory speaker;
    static BFNoteFactory note;
    arr.push_back(&pic);
    arr.push_back(&chart);
    arr.push_back(&passage);
    arr.push_back(&speaker);
    arr.push_back(&note);
}

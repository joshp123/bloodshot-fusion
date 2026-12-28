# AGENTS.md — bloodshot-fusion

`bloodshot-fusion` is a **public, pure-Blood (0.0.25)** compiler, GPU Fuse generator, and URL-first Tweet intake engine for DaVinci Resolve Fusion.

## Hard Boundaries

1. **Zero Python.** All scene compilation, DAG expression inlining, `.drfx` ZIP packaging, MTSDF font validation, Chrome CDP tweet capture/reflow, shift-left preflight, pixel verification, and MCP serving live in compiled Blood (`toolchain: "0.0.25"`). Never add Python helpers, scripts, or test harnesses.
2. **Public repository hygiene.** Never commit real podcast footage, private tweets/captures, personal paths, external volume names, T3 thread links, or private show tokens. All tests and fixtures in git must be synthetic or openly licensed assets.
3. **One scene IR, honest baselines.** Every design compiles to both DAG-inlined stock Fusion nodes and (when eligible) a DoD-enabled GPU Fuse from one Blood scene. Never benchmark against unoptimised stock expressions or claim speedups without paired, apples-to-apples Resolve measurements.
4. **DaVinci Resolve owns editorial state.** Once placed on a timeline, clips keep real thumbnails, editable Inspector controls, manual trims, rolls and keyframes. Never require compiler regeneration for ordinary editorial tweaks.

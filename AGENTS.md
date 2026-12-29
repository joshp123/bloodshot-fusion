# Agent Instructions

## Upstream Blood and Bloodshot cadence (IMPORTANT)

`anomalyco/blood` and `anomalyco/bloodshot` are moving extremely fast (multiple commits per hour, frequent toolchain bumps).
- **Check upstream daily (or hourly during active work)** via `gh api repos/anomalyco/blood/releases/latest` and `gh api repos/anomalyco/bloodshot/commits?per_page=5` (plus active PRs/branches like `chore/bump-blood-*`).
- Pin exact revisions in `devenv.yaml` (no fork needed): bump `blood-src`, `bloodshot-src`, and the `blood` release URL + SHA-256 in `devenv.nix`, then re-run `devenv shell -- blood check` and tests.
- Never edit files inside `bloodshot/` directly (`devenv` owns that directory via `rsync`). If a temporary upstream patch is ever needed, apply it declaratively inside `devenv.nix`.

## Architecture boundaries

- **Layer 1 (`packages/tweet`):** Pure offline X post primitive in real Bloodshot (Chirp via CoreText, SVG icons, linear-light Lanczos5 mipmaps, full quoted tweets, pinned author headers, live reflow). Transparent by default. Zero show colours, margins, network calls, or episode timestamps.
- **Post Fetcher (`packages/x_fetch`):** Separate pure-Blood URL/ID -> local `<posts_dir>/<id>.json` + media/avatar fetcher (local cache first, public JSON API second, read-only `trawl` CLI fallback). Never linked into the OpenFX dylib.
- **Layer 2 (`packages/design`):** Library-only design system (`Look`, neutral palettes + `#RRGGBB` overrides, central font-slot registry `16..=31` vs `32..=63`, `TweetCard`, `PictureCard`, `ChartCard`, `PassageCard`, `SpeakerBadge`, `NoteOverlay`, single `ofx_schema.blood`). Zero `@export` or `provide` statements so downstream shows can link `design` into a single combined catalogue dylib.
- **OpenFX Host (`packages/ofx_host` + `ofx/bf_ofx_metal.m`):** Thin stock cdylib wrapper (`build/libbf_host.dylib`) loaded by zero-C++ pure C/ObjC Metal OpenFX 1.4 bundle `BloodshotFusion.ofx.bundle` (32 plugin slots, `pass_time`, 16-bit linear `RGBA16Float` Metal GPU-to-GPU handoff, per-slot GPU fences, 512 MB VRAM LRU budget, strict fail-closed error handling).
- **Authoring & Placement (`packages/resolve`):** Typed Blood `Show` / `EditPlan` / `At` / `Cue` / `show.said(...)` API + compiled `bf` CLI talking to DaVinci Resolve via Blackmagic's native Lua engine (`fuscript -l lua`). Resolve owns the timeline once placed; sync persists 3-way state on each Fusion node via `SetData("BF_SYNC", ...)` (leaving `Comments` untouched) so Speed Editor trims, rolls, markers, and Inspector edits survive re-syncs.
- **Zero Python and zero C++ in this repo.** Keep all private episode data, personal screenshots, brand tokens, and show assets outside this public repository.

# Agent Instructions

## Upstream Blood and Bloodshot cadence (IMPORTANT)

`anomalyco/blood` and `anomalyco/bloodshot` are moving extremely fast (multiple commits per hour, frequent toolchain bumps).
- **Check upstream daily (or hourly during active work)** via `gh api repos/anomalyco/blood/releases/latest` and `gh api repos/anomalyco/bloodshot/commits?per_page=5` (plus active PRs/branches like `chore/bump-blood-*`).
- Pin exact revisions in `devenv.yaml` (no fork needed): bump `blood-src`, `bloodshot-src`, and the `blood` release URL + SHA-256 in `devenv.nix`, then re-run `devenv shell -- blood build` and tests.
- Never edit files inside `bloodshot/` directly (`devenv` owns that directory via `rsync`). If a temporary upstream patch is ever needed, apply it declaratively inside `devenv.nix`.

## Architecture boundaries

- **Layer 1 (`packages/tweet`):** Pure raw X post primitive in real Bloodshot (Chirp via CoreText, SVG icons, linear-light Lanczos5 mipmaps, live reflow). Transparent by default. Zero show colours, margins, or episode timestamps.
- **Layer 2 (`packages/design`):** Generic design system (`Look`, `TweetCard`, `PictureCard`, `ChartCard`, `PassageCard`, `SpeakerBadge`, `NoteOverlay`, `ofx_schema.blood`). Single Blood schema drives OpenFX registration, Fusion `.setting` templates, and Bloodshot `FilmParams` with zero drift.
- **Host / OpenFX (`ofx/bf_ofx_metal.m` + `packages/design/plugin.blood` + `graphic_plugin.blood`):** Zero-C++ pure C/ObjC Metal OpenFX 1.4 host loading the Bloodshot shared library (`--emit cdylib`), handing Bloodshot's 16-bit linear `RGBA16Float` Metal texture straight to Resolve's Metal queue asynchronously (zero CPU readback, zero 8-bit quantization). Wrapped in 6 native Fusion Generators + stationary-card `BF Scroll Reveal` Fusion Transition.
- **Placement (`packages/resolve_cli`):** Compiled Blood CLI (`bf`) talking directly to DaVinci Resolve via Blackmagic's native Lua engine (`fuscript -l lua`) and read-only `ResolveMCP` (`templates`, `sync`, `apply`, `inspect`, `patch`, `list`, `render-tests`). Resolve owns the timeline once placed; `sync` reconciles by stable Blood ID with a 3-way diff stored on the Fusion node so manual trims, rolls, markers, and Inspector edits are preserved.
- **Zero Python and zero C++ in this repo.** Keep all private episode data, personal screenshots, and show assets outside this public repository.

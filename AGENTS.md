# Agent Instructions

## Upstream Blood and Bloodshot cadence (IMPORTANT)

`anomalyco/blood` and `anomalyco/bloodshot` are moving extremely fast (multiple commits per hour, frequent toolchain bumps).
- **Check upstream daily (or hourly during active work)** via `gh api repos/anomalyco/blood/releases/latest` and `gh api repos/anomalyco/bloodshot/commits?per_page=5` (plus active PRs/branches like `chore/bump-blood-*`).
- Pin exact revisions in `devenv.yaml` (no fork needed): bump `blood-src`, `bloodshot-src`, and the `blood` release URL + SHA-256 in `devenv.nix`, then re-run `devenv shell -- blood build` and tests.
- Never edit files inside `bloodshot/` directly (`devenv` owns that directory via `rsync`). If a temporary upstream patch is ever needed, apply it declaratively inside `devenv.nix`.

## Architecture boundaries

- **Layer 1 (`packages/tweet`):** Pure raw X post primitive in real Bloodshot (Chirp via CoreText, SVG icons, linear-light Lanczos5 mipmaps, live reflow). Transparent by default. Zero show colours, margins, or episode timestamps.
- **Layer 2 (`packages/design`):** Show design system (`Look`, `TweetCard`, shared tokens, 16-bit linear compositing, velocity-driven directional blur). Compiles reusable parameterized Resolve templates with zero episode timestamps.
- **Host / OpenFX (`ofx/` + `packages/design/plugin.blood`):** Thin OpenFX Metal plugin hosting the compiled Bloodshot shared library (`--emit cdylib`), wrapped in a native Fusion Generator (`GroupOperator` with 0 inputs, 1 output) plus stationary-card Fusion Transition (`BF Scroll Reveal`) so both humans (Inspector + Fusion page + Speed Editor) and agents (`GetInput`/`SetInput`/`BezierSpline`) edit the exact same published controls with zero Media Pool placeholders.
- **Placement (`packages/resolve_cli`):** Compiled Blood CLI (`bf`) talking directly to ResolveMCP (`templates`, `sync`, `inspect`, `patch`, `list`, `render-tests`). Resolve owns the timeline once placed; `sync` reconciles by stable Blood ID with a 3-way diff stored on the Fusion node (`Comments`) so manual trims, rolls, markers, and Inspector edits are preserved.
- **Zero Python files or tooling in this repo.** Keep all private episode data, personal screenshots, and show assets outside this public repository.

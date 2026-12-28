# Authoring and Compiler Architecture

| Change | Where it belongs |
| --- | --- |
| New number, headline, stop, toggle, timing or keyframe | Resolve Edit Inspector on the placed clip |
| Different tweet or screenshot with the same treatment | Bind the new Media Pool still to the installed effect |
| New framing, controls or choreography | A Blood scene compiled once into a kit |
| New drawing or GPU primitive | The `bloodshot-fusion` compiler and Fuse templates |

A Blood design produces **defaults**. Once placed on a timeline, the clip owns its edits in Resolve. Reopening a project requires neither the compiler nor an agent.

## Build and install (pure Blood 0.0.25)

```sh
blood check --all-errors
blood test --release
blood build bloodshot_fusion.main --release --opt 3 -o build/bloodshot-fusion
./build/bloodshot-fusion build-all -o kits
./build/bloodshot-fusion install kits/Tweet --gpu --force
```

Everything—scene IR, validation, DAG-inlined Stock codegen, GPU Fuse codegen, `.drfx` zip packaging (`pkg/zip`), PNG inspection (`pkg/image`), Chrome CDP capture (`pkg/http`), and MCP JSON-RPC (`pkg/jsonrpc`)—is compiled directly into the standalone `bloodshot-fusion` binary.

## Coordinate system and primitives

Designs work in a `960 x 540` top-left coordinate space (`1` design unit = `4` UHD pixels):

| Primitive | Module | Purpose |
| --- | --- | --- |
| `slider`, `words` | `src/scene.blood` | Publish a numeric/menu/checkbox or text control with a stable ID |
| `cue`, `transition` | `src/scene.blood` | Shared eased `0..1` progress (`Smoothstep`, `EaseInOut`, `Whip`, `Snap`, exact cubic Bezier) |
| `box`, `label` | `src/scene.blood` | Rectangle and typographic label drawn by Stock Shapes and GPU MTSDF |
| `image` | `src/media.blood` | Bundled artwork plate with source-pixel crop and fixed screen viewport |
| `source` | `src/source.blood` | Moving window over a full-resolution Media Pool still with projected anchor coordinates |
| `tweet` | `src/tweet.blood` | Unified desktop X tweet renderer with dual 4x/3x DPR, 9 modes, band collapsing, and linked quote |
| `rule`, `underline`, `brackets`, `columns` | `src/composition.blood` | Composed graphics built from the orthogonal primitives above |

## Dual backend compilation

### 1. DAG-inlined Stock Fusion (`src/stock.blood`)

Stock graphs emit native Fusion tools (`GroupOperator`, `sRectangle`, `sText`, `sMerge`, `sRender`, `MediaIn`, `TimeStretcher`, `Merge`, `RectangleMask`).

Instead of routing animated properties through a central helper `Beats` node (whose cross-tool expression chains force Fusion to re-evaluate expressions hundreds of times per frame), the compiler topologically sorts each expression's `Beats.*` dependencies and emits flat local Lua (`:local calcA=...; return ...`). Solid backdrops are pre-linearised at compile time from Rec.709 Gamma 2.4 to linear DaVinci Wide Gamut, eliminating per-frame `ColorSpaceTransform` nodes.

### 2. DoD-aware GPU Fuses (`src/gpu.blood`, `gpu/Bands.fuse.in`, `gpu/Canvas.fuse.in`)

GPU kits compile into two shared DCTL/Metal kernels:

- **`Bands.fuse.in` (Tweet compositor):**
  - `REG_SupportsDoD = true` and `IMG_DeferAlloc = not req:IsPreCalc()` with `ImgRectI` tight bounding boxes (full-frame only when an opaque solid backdrop is active).
  - Weak-keyed per-instance cache (`instance_cache[self]`) so multiple clips in a comp never thrash.
  - Explicit `native_grid` 1:1 bypass on stationary aligned holds (0/255 delta), 4-tap vertical-only Mitchell-Netravali during 1:1 scroll, and linear-light supersampling on downscale.
- **`Canvas.fuse.in` (Vector & typography compositor):**
  - `REG_SupportsDoD = true`, `IMG_DeferAlloc`, tight ink-bbox DoD, and per-instance hold caching evaluated before layout.
  - 16-bit **MTSDF** (`assets/spartan.png` + `assets/spartan.json` built by `c/atlas.c` with 32/48-step Bezier flattening and true signed distance in alpha) with automatic true-SDF fallback at small screen pixel ranges or sharp corners.
  - O(log N) binary search over sorted glyph runs inside 30x30 design-unit tiles, plus analytical SDF rounded boxes, strokes, and soft shadows.

## Regenerating the 16-bit MTSDF atlas

On macOS, `c/atlas.c` reads CoreText glyph outlines and emits both the 16-bit RGBA MTSDF PNG and JSON metrics:

```sh
clang -O2 -framework CoreText -framework CoreGraphics -framework CoreFoundation -framework ImageIO -framework UniformTypeIdentifiers c/atlas.c -o /tmp/bf-atlas
/tmp/bf-atlas assets/LeagueSpartan-ExtraBold.ttf assets/spartan.png assets/spartan.json
rm /tmp/bf-atlas
```

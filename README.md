<div align="center">

# Bloodshot Fusion

**[Bloodshot](https://github.com/anomalyco/bloodshot) motion graphics you can edit in DaVinci Resolve.**

[Architecture](#architecture) · [Generators](#generators) · [Install](#install) · [Examples](#examples) · [Show API and CLI](#show-api-and-cli) · [Custom show extensions](#custom-show-extensions)

</div>

Make room for a chart beside a quote without shrinking the type. Narrow the
text box in Resolve and the words wrap. The highlight splits across two
lines, still covering the exact words you picked.

<a href="docs/media/examples/split.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/split-still.webp">
    <img src="docs/media/examples/split.webp" alt="A quote narrows beside a chart while its phrase highlight splits across two lines." width="880">
  </picture>
</a>

[Watch the layout change · MP4](docs/media/examples/split.mp4) · [Blood source](examples/gallery/split.blood)

## Architecture

Bloodshot Fusion is split into five orthogonal Blood packages and a pure C/Objective-C Metal OpenFX 1.4 host (zero Python, zero C++):

| Package | Role |
|---|---|
| [`packages/tweet`](packages/tweet/tweet.blood) | **Layer 1:** Pure offline X post renderer (CoreText Chirp typography, SVG icons, linear-light Lanczos5 mipmaps, full quoted tweets, pinned headers, live reflow). Transparent by default, zero network or show tokens. |
| [`packages/x_fetch`](packages/x_fetch/x_fetch.blood) | Standalone post fetcher (`URL` or status ID to cached `<id>.json` + avatars/media + recursive quotes). Local cache first, public JSON API second; fails loudly rather than fabricating placeholder post data. Never linked into the OpenFX dylib. |
| [`packages/design`](packages/design/look.blood) | **Layer 2 (library-only):** Parameterised show `Look`, neutral palettes with `#RRGGBB` overrides, central font-slot registry (`16..=31` stock, `32..=63` channel extensions), single [`ofx_schema.blood`](packages/design/ofx_schema.blood), and six graphic primitives. |
| [`packages/ofx_host`](packages/ofx_host/host.blood) + [`ofx/bf_ofx_metal.m`](ofx/bf_ofx_metal.m) | Thin stock `cdylib` wrapper (`libbf_host.dylib`) loaded by `BloodshotFusion.ofx.bundle`. Hands Bloodshot's 16-bit linear `RGBA16Float` Metal texture straight to Resolve's Metal queue asynchronously with per-slot GPU fences, a byte-budgeted VRAM LRU cap (`BF_VRAM_BUDGET_MB`, default 512 MB), and strict fail-closed error handling. |
| [`packages/resolve`](packages/resolve/show.blood) | Strongly-typed Blood authoring API (`Show`, `EditPlan`, `At`, `Cue`, spoken-word caption cues via `show.said(...)`), Fusion template generator, and 3-way idempotent Resolve sync stored in Fusion `SetData("BF_SYNC")` (leaving `Comments` untouched). |

## Generators

Drag a generator onto a track above your footage. Each copy is an independent
clip: trim it with a Speed Editor, keyframe its controls in the Inspector, or
open the group on the Fusion page.

- **[BF Tweet](packages/design/tweet_card.blood).** Live-reflowing saved X posts with full quoted tweets, optional pinned author headers, phrase highlighting, and direct Inspector controls for backdrop colour, card paper, theme, and shadow. Join adjacent tweet clips with **BF Scroll Reveal** to scroll through one stationary card while keeping the cut rollable.
- **[BF Picture](packages/design/picture.blood).** Photos and UI screenshots with Lanczos5 mipmaps, pan/zoom, and image-locked callouts (rounded box, ring/pill, or dim spotlight).
- **[BF Chart](packages/design/chart.blood).** Horizontal bar and vertical column charts with staggered reveal, focus dimming, callout rings in both orientations, and per-bar `#RRGGBB` colours.
- **[BF Passage](packages/design/passage.blood).** Editorial excerpts with CoreText reflow, word-locked animated highlights, and velocity-blurred scrolling.
- **[BF Speaker](packages/design/speaker.blood).** Generic lower-third cards (scaled by `badge_scale`, tilted by `tilt_deg`) or custom full-frame show sticker artwork driven by `Look.speaker_sticker`.
- **[BF Note](packages/design/note.blood).** Independent overlays over footage: tilted sticker asides, upright labels, camera callout boxes, solid pills, and true vector ellipse rings (`ShapePath.ellipse`).

## Install

Build from source on **macOS with Apple silicon** using DaVinci Resolve Studio 21.2,
its OpenFX SDK, Xcode Command Line Tools, and [devenv](https://devenv.sh/).
[`devenv.yaml`](devenv.yaml) pins Blood and Bloodshot for the
[`0.0.26` toolchain](workspace.blood).

Close Resolve and build from the repository root:

```sh
mkdir -p build
devenv shell -- sh -ec '
  blood build ofx_host --emit cdylib -o build/libbf_host.dylib
  blood build bf_cli.main -o build/bf
  make -C ofx
'
```

Install `BloodshotFusion.ofx.bundle` once for all six generators (remove any older
`BFTweet.ofx.bundle` first so Resolve does not see duplicate plugin IDs), then
write the [Fusion templates](packages/resolve/templates.blood):

```sh
ditto build/BloodshotFusion.ofx.bundle "$HOME/Library/OFX/Plugins/BloodshotFusion.ofx.bundle"
./build/bf templates --out "$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Templates"
```

When launching Resolve with plugins in `$HOME/Library/OFX/Plugins`, set
`OFX_PLUGIN_PATH="$HOME/Library/OFX/Plugins"` (or install system-wide under
`/Library/OFX/Plugins/BloodshotFusion.ofx.bundle`). On the Edit page, open
**Effects Library → Generators → Bloodshot** and drag any generator onto the
timeline. For display typography, set **Display Font** to a `.ttf`/`.otf` path
(such as [`assets/LeagueSpartan-ExtraBold.ttf`](assets/LeagueSpartan-ExtraBold.ttf));
**BF Tweet** reads `Chirp-Regular.woff2` and `Chirp-Bold.woff2` from **Fonts Folder**.

## Examples

The public [gallery](examples/gallery/main.blood) is an idiomatic Bloodshot
`ReelPlan` + `Seq` + `Prop` film driven through `bloodshot.run_cli`. Every shot
evaluates purely from `sample.t_ns`, supports `--lint --json`, `--stills`, and
`--render`, and isolates single demos via `BF_GALLERY_DEMO`.

| Example | Video | Blood |
|---|---|---|
| Quote and chart | [Play](docs/media/examples/split.mp4) | [split.blood](examples/gallery/split.blood) |
| Photo zoom | [Play](docs/media/examples/picture.mp4) | [picture.blood](examples/gallery/picture.blood) |
| Dim spotlight | [Play](docs/media/examples/spotlight.mp4) | [spotlight.blood](examples/gallery/spotlight.blood) |
| Bars and columns | [Play](docs/media/examples/chart.mp4) | [chart.blood](examples/gallery/chart.blood) |
| Scrolling passage | [Play](docs/media/examples/passage.mp4) | [passage.blood](examples/gallery/passage.blood) |
| Three overlays | [Play](docs/media/examples/overlays.mp4) | [overlays.blood](examples/gallery/overlays.blood) |
| NASA post | [Play](docs/media/examples/tweet.mp4) | [tweet.blood](examples/gallery/tweet.blood) |

### Verify and render locally

```sh
devenv shell -- blood build gallery.main -o build/gallery
./build/gallery --lint --json
./build/gallery --stills /tmp/bf-gallery-stills --at f60,f240,f480
BF_GALLERY_DEMO=chart ./build/gallery --render /tmp/bf-chart.mp4
```

<a href="docs/media/examples/picture.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/picture-still.webp">
    <img src="docs/media/examples/picture.webp" alt="Earthrise zooms on the right while the image-locked ring follows Earth." width="720">
  </picture>
</a>

[Watch the zoom · MP4](docs/media/examples/picture.mp4) · [Blood source](examples/gallery/picture.blood) · [NASA / Bill Anders](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/)

<a href="docs/media/examples/chart.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/chart-still.webp">
    <img src="docs/media/examples/chart.webp" alt="Horizontal bars and vertical columns share one inline data format." width="720">
  </picture>
</a>

[Watch both layouts · MP4](docs/media/examples/chart.mp4) · [Blood source](examples/gallery/chart.blood) · [Verdict badges still](docs/media/chart.png)

<a href="docs/media/examples/passage.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/passage-still.webp">
    <img src="docs/media/examples/passage.webp" alt="A word-locked highlight crosses a line break and scrolls with the excerpt." width="720">
  </picture>
</a>

[Watch the passage scroll · MP4](docs/media/examples/passage.mp4) · [Blood source](examples/gallery/passage.blood)

<a href="docs/media/examples/overlays.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/overlays-still.webp">
    <img src="docs/media/examples/overlays.webp" alt="Mission pill, speaker badge, and callout ring animate independently over footage." width="720">
  </picture>
</a>

[Watch the three overlays · MP4](docs/media/examples/overlays.mp4) · [Blood source](examples/gallery/overlays.blood)

### Tweets

**BF Tweet** reads saved post bundles locally and never makes network requests
inside Resolve. Use `bf fetch` (or [`packages/x_fetch`](packages/x_fetch/x_fetch.blood))
before syncing to populate `<posts_dir>/<id>.json` along with avatars, media,
and recursive quoted posts:

```sh
./build/bf fetch https://x.com/NASA/status/2040175881360941184 --out "$PWD/posts"
```

<a href="docs/media/examples/tweet.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/tweet-still.webp">
    <img src="docs/media/examples/tweet.webp" alt="NASA post rendered with Chirp typography, paired photos, and animated phrase highlight." width="720">
  </picture>
</a>

[Watch the NASA post · MP4](docs/media/examples/tweet.mp4) · [Blood source](examples/gallery/tweet.blood) · [Original post](https://x.com/NASA/status/2040175881360941184)

## Show API and CLI

Channel repositories define their brand tokens once as a [`design.Look`](packages/design/look.blood)
and author episodes directly in typed Blood using [`resolve.Show`](packages/resolve/show.blood):

```blood
let show = resolve.Show.new(my_show_look(assets_dir), 25u32)
show.load_captions_tsv("$assets_dir/captions.tsv")?

show.tweet_exchange(resolve.TweetExchange {
    id: "ep01.exchange"
    url: "https://x.com/example/status/2040175881360941184"
    at: .timecode("00:03:35:00")
    quoted_scroll: .Some(.glide(show.said("many thousands")?, show.said("many thousands")? + 1.3))
    pin_author: true
    highlight_phrase: "Artemis II"
})?

(move show).finish().sync_to_resolve(resolve.SyncOptions {
    project: "Episode 1", timeline: "Main Cut"
})?
```

### Truly idempotent Resolve sync

- Sync metadata lives on each Fusion Generator node via `SetData("BF_SYNC", ...)` and survives project save, close, and reopen without touching `Comments`.
- Re-syncing reconciles every generator, media clip, transition, scalar input, and `BezierSpline` via 3-way diff: manual Speed Editor trims, rolls, markers, and Inspector edits are preserved; removed splines clear cleanly; simultaneous edits to the same control fail with conflict (exit code `3`) unless `--force` is passed.
- By default `sync_to_resolve` edits the currently open matching project and timeline. `create_fresh: true` refuses to overwrite existing projects, and `delete_after: true` requires both `create_fresh: true` and a render target.

### `bf` CLI commands

```sh
./build/bf templates --out "<Fusion Templates Dir>" [--schema custom-plugins.json]
./build/bf fetch <x-url-or-id> --out <posts-dir>
./build/bf list
./build/bf inspect --id <stable-id>
./build/bf patch --id <stable-id> [--text-size 44] [--box-width 1180] [--highlight "..."]
./build/bf sync-tweet --project "<Project>" --id <stable-id> --url <url-or-id> --posts <dir> --fonts <dir>
```

Set `BF_RESOLVE_SSH=<host>` to drive DaVinci Resolve remotely over SSH via Blackmagic's native `fuscript -l lua`.

## Custom show extensions

Because [`packages/design`](packages/design/package.blood) is library-only (no `@export` or `provide` statements), a downstream show with its own OpenFX generators can compile **one** combined catalogue `cdylib` that re-exports `design.stock_*` alongside custom `OfxPluginDef` entries (up to 32 plugins total, with `pass_time: true` for shot-local time/fps and font slots `32..=63` reserved for custom typefaces). Point `BF_DYLIB` to that dylib and generate Fusion templates with `bf templates --schema <custom-schema.json>`.

## Assets

[League Spartan](https://github.com/theleagueof/league-spartan) is distributed under the [SIL Open Font License](assets/OFL.txt).
[Earthrise](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/) is by NASA / Bill Anders.

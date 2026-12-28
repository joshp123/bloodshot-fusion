<div align="center">

# Bloodshot Fusion

**Write a graphic in [Blood](https://github.com/anomalyco/blood). Edit each copy natively in DaVinci Resolve.**

[Install](#install) · [Tweets](#tweets) · [Benchmarks](#benchmarks) · [Authoring](docs/authoring.md) · [MCP & CLI](#cli-and-mcp)

[![Earthrise, a Resolve title with a locator attached to the photograph](docs/media/earthrise.png)](docs/media/earthrise.mp4)

[Watch Earthrise in UHD](docs/media/earthrise.mp4) · [Read the Blood source](examples/earthrise.blood) · [Photograph by NASA / Bill Anders](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/)

</div>

Author a reusable 2D graphic once in pure Blood 0.0.25. One compiler emits both a **DAG-inlined native Fusion graph** (zero helper `Beats` node, every mark editable on the Fusion page) and a **DoD-aware GPU Fuse** (`REG_SupportsDoD = true`, `IMG_DeferAlloc = true`, 16-bit MTSDF typography) with identical Inspector controls.

No Python. No runtime dependency on the compiler or an agent during playback. Every edit lives in the Resolve project.

## Install

The [prebuilt kits](kits) target **DaVinci Resolve Studio 21.2.x on Apple silicon, UHD 25p, DaVinci Wide Gamut / DaVinci Intermediate** with Rec.709 Gamma 2.4 output.

1. For stock `BF Forecast` and `BF Earthrise`, install [League Spartan ExtraBold](assets/LeagueSpartan-ExtraBold.ttf) in Font Book. The GPU kits bundle their own 16-bit MTSDF glyph atlas.
2. Build the standalone binary once (requires [Blood 0.0.25](https://github.com/anomalyco/blood)):

```sh
blood build bloodshot_fusion.main --release --opt 3 -o build/bloodshot-fusion
```

3. With Resolve closed, install the drop-in kits you need:

```sh
./build/bloodshot-fusion install kits/Tweet
./build/bloodshot-fusion install kits/Tweet --gpu
./build/bloodshot-fusion install kits/Forecast
./build/bloodshot-fusion install kits/Forecast --gpu
./build/bloodshot-fusion install kits/Earthrise
./build/bloodshot-fusion install kits/Earthrise --gpu
./build/bloodshot-fusion install kits/Passage
```

4. Open Resolve. Drag **BF Tweet** or **BF Tweet GPU** from **Edit -> Effects -> Bloodshot Fusion** onto a desktop X capture still on the timeline, or drag **BF Forecast** / **BF Forecast GPU** from **Titles**. Both Stock and GPU expose identical Inspector controls.

## Examples

| Kit | Type | Use it for | Editable in Resolve |
| --- | --- | --- | --- |
| [Tweet](examples/tweet.blood) | Effect | Pixel-perfect X posts and quoted originals | Show mode (9 modes incl. Whole tweet and Reading stops), keyframeable Stop 1..8, hold, travel, Picture, Community Note, Pin author, Views, Placement, Background, Size |
| [Forecast](examples/forecast.blood) | Title | Data chart that narrows to highlighted series | Headline, station, date, bar values, labels, focus timing |
| [Earthrise](examples/earthrise.blood) | Title | Photograph with transform-locked callout | Headline, move time, push-in zoom, source media |
| [Passage](examples/passage.blood) | Effect | Reading window over any full-res screenshot | First/last row, visible rows, hold, scroll time, placement, opacity, anchored underline |

[![Nine values before focus](docs/media/forecast.png)](docs/media/forecast-stock.mp4)
[![Three retained values](docs/media/focus.png)](docs/media/forecast-gpu.mp4)

## Tweets

**BF Tweet** is URL-first and pixel-perfect against `x.com`:

```sh
# 1. Capture desktop 3x (1782 px beside camera) + 4x (2376 px centred) + quoted original + verified offline snapshot
./build/bloodshot-fusion tweet-capture "https://x.com/user/status/1234567890" -o captures/post

# 2. Shift-left preflight: reading pace (wpm), whole-tweet vs reading stops, exact Fusion inputs
./build/bloodshot-fusion tweet-preflight captures/post/tweet.json --duration-frames 200

# 3. Deterministic offline reflow (zero network, frozen counts) at any custom CSS width
./build/bloodshot-fusion tweet-reflow captures/post/tweet.json --css-width 460 --dpr 3 --out-name side-460

# 4. Strict 0/255 pixel check on stationary 1:1 UHD frames exported from Resolve
./build/bloodshot-fusion verify-pixels --source captures/post/desktop-3x.png --frame exported.png \
  --row-start 24 --row-end 960 --at-x 1922 --at-y 387
```

At intake, `tweet-capture` freezes the live DOM, CSS, `TwitterChirp` woff2 fonts, and images into a self-contained `snapshot.html`, reloads it offline with network blocked, and verifies **0/255 max RGB delta** against the live capture before accepting the bundle. Stationary 1:1 Resolve frames match the Chrome PNG to **0/255** on both Stock and GPU. [Full Tweet guide](docs/tweets.md).

## Benchmarks

Measured inside **DaVinci Resolve Studio 21.2.1 on Apple M4 (16 GB)**, UHD 3840x2160 25p, DaVinci WG / DaVinci Intermediate -> Rec.709 Gamma 2.4, Render Cache OFF, alternating paired runs against our own DAG-inlined Stock compiler:

| Workload (125 UHD frames) | Stock (DAG-inlined) | GPU (DoD + DeferAlloc) | Median paired speedup |
| --- | ---: | ---: | ---: |
| **BF Tweet** side-by-side over camera (`1790x842..1148` DoD, Quote->Tweet scroll) | 47.28 s | 1.99 s | **24.38x** (**15.59x** moving) |
| **BF Tweet** full-frame Blue + Pin author + 4 stops (`2376x5864` 4x capture) | 69.76 s | 16.75 s | **5.08x** (**3.65x** moving) |
| **BF Forecast** 9-to-3 bar chart (`3669x1997` DoD, 16-bit MTSDF) | 6.76 s | 1.13 s | **5.98x** (**2.16x** moving) |

The DAG-inlined Stock compiler itself eliminates 174 `Beats.*` cross-references into flat local Lua per expression (~22x faster than uninlined Fusion expression chains with 0/255 pixel difference). [Full benchmark methodology and raw runs](bench/README.md).

## CLI and MCP

`bloodshot-fusion` ships as one native executable with both CLI commands (`build-all`, `install`, `tweet-capture`, `tweet-reflow`, `tweet-preflight`, `verify-pixels`, `compare-frames`, `self-test`) and a JSON-RPC 2.0 stdio MCP server (`./build/bloodshot-fusion mcp`).

## Assets

[League Spartan](https://github.com/theleagueof/league-spartan) and its 16-bit MTSDF atlas (`assets/spartan.png`, `assets/spartan.json`) are distributed under the [SIL Open Font License](assets/OFL.txt). The [Apollo 8 image](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/) is credited to NASA / Bill Anders under NASA media guidelines.

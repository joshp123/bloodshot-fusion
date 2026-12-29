<div align="center">

# Bloodshot Fusion

**Editable [Bloodshot](https://github.com/anomalyco/bloodshot) graphics for DaVinci Resolve, written in [Blood](https://github.com/anomalyco/blood).**

[Generators](#generators) · [Install](#install) · [Examples](#examples) · [CLI](#cli-and-mcp) · [Stock and GPU kits](#stock-and-gpu-kits)

<img src="docs/media/picture-1x.png" alt="Earthrise at 1× with a ring around Earth" width="35%">
<img src="docs/media/picture-2x.png" alt="Earthrise at 2× with the same ring still centred on Earth" width="35%">

[BF Picture at 1× and 2×](#zoom-in-on-a-detail) · [Photograph by NASA / Bill Anders](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/)

</div>

## Generators

Drag a generator onto a track above your footage. Each copy is a separate clip.
Trim it on the timeline, keyframe its controls in the Inspector or open the
group on the Fusion page. All six use the same OpenFX bundle and Metal renderer.

- **[BF Picture](packages/design/picture.blood).** Pan and zoom across a photo or screenshot.
  A box, ring or spotlight follows the part of the image you mark.
- **[BF Chart](packages/design/chart.blood).** Reveal bars or columns in sequence, then
  dim all but the ones you want to compare. Labels move with the bars.
- **[BF Passage](packages/design/passage.blood).** Scroll through an excerpt and highlight a
  phrase. The highlight follows the words when you change the type size or line width.
- **[BF Speaker](packages/design/speaker.blood).** Slide in a lower third from either side
  with a name and an optional role or handle.
- **[BF Note](packages/design/note.blood).** Add an aside, a section label or an outline
  over footage. Position it independently of the clips below.
- **[BF Tweet](packages/design/tweet_card.blood).** Lay out a saved X post with its photos,
  quotes and Community Note. Resize the card to rewrap the text, then scroll through it.

Join two adjacent BF Tweet clips with **[BF Scroll Reveal](packages/resolve_cli/templates.blood)**.
The posts scroll through one stationary card. You can still roll the cut between them.

## Install

Build from source on **macOS with Apple silicon** using DaVinci Resolve Studio 21.2, its
OpenFX SDK, Xcode Command Line Tools and [devenv](https://devenv.sh/).
The [development environment](devenv.yaml) pins Blood and Bloodshot for the
[`0.0.26` toolchain](workspace.blood).

Close Resolve and build from the repository root.

```sh
mkdir -p build
devenv shell -- sh -ec '
  blood build design --emit cdylib -o build/libbf_tweet.dylib
  blood build resolve_cli.main -o build/bf
  make -C ofx
'
```

Install `BFTweet.ofx.bundle` once for all six generators. Then write the
[Fusion templates](packages/resolve_cli/templates.blood) to your user account.

```sh
sudo ditto build/BFTweet.ofx.bundle /Library/OFX/Plugins/BFTweet.ofx.bundle
./build/bf templates --out "$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Templates"
```

Open Resolve. On the Edit page, go to **Effects Library → Generators → Bloodshot**
and drag **BF Chart** onto the timeline. For the examples below, set **Fonts Folder**
on each clip to the full path of this repository's [assets](assets/) directory.

## Examples

These stills show the output of the Bloodshot renderer, cropped to each graphic.
Use a 1920 × 1080 or 3840 × 2160 timeline to match the layouts.

### Zoom in on a detail

To reproduce the two frames at the top, point **Image Path** in BF Picture at
[earthrise.jpg](assets/earthrise.jpg). Set **Max Height** to `800` and **Theme**
to **Dark Slate**. Turn on **Show Highlight**, choose **Ring / Pill** and set
**Accent** to **Electric Lime**.

| Inspector controls | Values |
|---|---|
| Target X, Target Y | `0.567`, `0.516` |
| Target Width, Target Height | `0.21`, `0.21` |
| Pan X, Pan Y | `0.567`, `0.57` |

Keyframe **Zoom** from `1` to `2`. The target coordinates are fractions of the
original image's width and height, so the ring moves and grows with Earth.

### Emphasise one bar

In BF Chart, set **Title** to `Shots by scene`, **Box Width** to `800` and
**Max Height** to `520`. Paste this line into **Data**.

```text
Harbour:12;Market:31:focus:Most;Rooftop:18;Station:24
```

Keyframe **Reveal** from `0` to `1` to grow the bars. The `focus` field marks
Market in blue and `Most` adds a label beside its value. Raise **Focus** to `1`
to dim the other three bars.

<img src="docs/media/chart.png" alt="Four bars with Market highlighted at 31 shots and tagged Most" width="480">

In Blood, the same settings live in a [`ChartCard`](packages/design/chart.blood).

```blood
let chart = design.ChartCard {
    title: "Shots by scene"
    data_spec: "Harbour:12;Market:31:focus:Most;Rooftop:18;Station:24"
    box_width: 800.0
    max_height: 520.0
    focus: 1.0
}
```

### Highlight a phrase across two lines

Set **Box Width** to `800` and **Text Size** to `48` in BF Passage.
Enter `The market scene has 31 of the 85 shots in the film.` in **Passage Text**
and `31 of the 85 shots` in **Highlight Phrase**. Keyframe **Highlight Wipe**
from `0` to `1` to mark the first exact match.

<img src="docs/media/passage.png" alt="BF Passage highlighting ‘31 of the 85 shots’ across a line break" width="480">

### Introduce a speaker and a scene

Set **Name** and **Handle / Role** in BF Speaker. On another track, set
**Role** in BF Note to **Section Label** and fill in **Text** and **Subtext**.
Each clip has its own **Reveal** control, so the scene label can stay up
after the name slides away.

<img src="docs/media/speaker.png" alt="BF Speaker showing Alex Chen, film editor" width="42%">
<img src="docs/media/note.png" alt="BF Note showing Scene 2, Market" width="33%">

## Tweets

BF Tweet uses the URL or ID to find a saved post locally. It makes no request to X.
Supply these files on the machine running Resolve.

- **Posts Folder** holds [`<id>.json`](packages/tweet/tweet.blood), the images it references
  and an [`icons/` folder](packages/tweet/icons.blood) with `badge.svg`, `reply.svg`,
  `repost.svg`, `like.svg`, `bookmark.svg` and `share.svg`.
- **Fonts Folder** holds `Chirp-Regular.woff2` and `Chirp-Bold.woff2`.

To put the post directly on an existing clip, use the **BF Tweet** effect
and enable **Composite Over Input Clip**.

## CLI and MCP

`bf templates` writes the six generators, the effect and the transition offline.
With Resolve open, [`bf list`](packages/resolve_cli/resolve_mcp.blood) reads the
current timeline through ResolveMCP. [`sync`, `inspect` and `patch`](packages/resolve_cli/main.blood)
currently support **BF Tweet** only.

```sh
./build/bf sync --id intro.post --url 12345 --posts "$PWD/posts" --fonts "$PWD/fonts"
./build/bf inspect --id intro.post
./build/bf patch --id intro.post --text-size 44
```

Here `12345` selects `posts/12345.json` and `intro.post` identifies the clip.
The first [`sync`](packages/resolve_cli/edit.blood) places it on V2. Repeat that
command after the patch and the text stays at `44`. Sync preserves trims, markers
and Inspector edits, and reports a conflict if you changed the same control in both places.

## Stock and GPU kits

The earlier [prebuilt kits](kits/) use stock Fusion nodes or GPU Fuses.
For the `bloodshot-fusion` compiler, capture commands and MCP server, use the
[0.2 checkout and instructions](https://github.com/joshp123/bloodshot-fusion/tree/4eac566af40afecf32460570480cad157296096a).
Its [Tweet effect](docs/tweets.md) reads browser captures and its [Passage effect](examples/passage.blood)
scrolls a screenshot.

[Watch Earthrise](docs/media/earthrise.mp4) · [Forecast with stock nodes](docs/media/forecast-stock.mp4) · [Forecast with a GPU Fuse](docs/media/forecast-gpu.mp4) · [Authoring guide](docs/authoring.md)

### Benchmarks

The [UHD benchmarks](bench/README.md) compare the stock and GPU kits.
They predate the OpenFX plug-in.

## Assets

[League Spartan](https://github.com/theleagueof/league-spartan) and its
[atlas](assets/spartan.png) are distributed under the [SIL Open Font License](assets/OFL.txt).
[Earthrise](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/) is by NASA / Bill Anders.

<div align="center">

# Bloodshot Fusion

**[Bloodshot](https://github.com/anomalyco/bloodshot) motion graphics you can edit in DaVinci Resolve.**

[Generators](#generators) · [Install](#install) · [Video examples](#examples) · [CLI](#cli-and-mcp) · [Stock and GPU kits](#stock-and-gpu-kits)

</div>

Make room for a chart beside a quote without shrinking the type. Narrow the
text box in Resolve and the words wrap. The highlight splits across two
lines, still covering exactly the words you picked.

<a href="docs/media/examples/split.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/split-still.webp">
    <img src="docs/media/examples/split.webp" alt="The quote narrows to make room for a chart. The highlight on ‘31 of the 85 shots’ splits across two lines." width="880">
  </picture>
</a>

[Watch the layout change in 1080p](docs/media/examples/split.mp4) · [Try it in Resolve](#make-room-for-a-chart)

## Generators

Drag a generator onto a track above your footage. Each copy is a separate clip.
Trim it on the timeline, keyframe its controls in the Inspector or open the
group on the Fusion page.

Build the templates once in [Blood](https://github.com/anomalyco/blood).
Bloodshot renders each frame inside Resolve through a Metal-accelerated OpenFX
bundle. An editor with the plug-in installed can change the graphics without
touching the code, exporting replacement overlays or relinking media.

If a script places a post and an editor trims it, the script can later
[change the type size](#cli-and-mcp) without undoing that trim.

- **[BF Picture](packages/design/picture.blood).** Mark a detail on a photograph or screenshot.
  Pan and zoom without keyframing the callout separately.
- **[BF Chart](packages/design/chart.blood).** Correct a value in the data. The bars,
  scale and labels update together.
- **[BF Passage](packages/design/passage.blood).** Highlight a phrase by typing it.
  The highlight stays with the words as you resize or scroll the excerpt.
- **[BF Speaker](packages/design/speaker.blood).** Change a name or role and the
  lower third fits the new text. You can also supply your own badge artwork.
- **[BF Note](packages/design/note.blood).** Time a label, aside or outline independently
  of the shot underneath it.
- **[BF Tweet](packages/design/tweet_card.blood).** Reflow a saved post and its quoted
  text. Choose whether to show pictures, a Community Note or engagement counts.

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
and drag **BF Chart** onto the timeline. For the display type in these examples,
set **Fonts Folder** to the full path of the [assets](assets/) directory.
[BF Tweet](#tweets) also needs the Chirp fonts.

## Examples

These seven clips come directly from the plug-in’s [Bloodshot renderer](packages/design/).
The strip below each graphic shows an animated control. Select any preview
for the six-second MP4 at 1080p and 50 fps.

### Make room for a chart

To recreate the [opening clip](docs/media/examples/split.mp4), put
`The market accounts for 31 of the 85 shots.` in **BF Passage**. Set
**Text Size** to `49` and **Highlight Phrase** to `31 of the 85 shots`.
Keyframe **Box Width** from `1150` to `532` and **Position X** from `0` to
`-309` to hold the left edge still.

On a second track, add [the chart below](#show-the-same-data-two-ways)
at **Position X** `283`, **Box Width** `584` and **Max Height** `370`.
You can now retime the chart's entrance without touching the quote.

### Zoom in on a detail

Both copies of [Earthrise](assets/earthrise.jpg) use the same target. Only
the right copy zooms in. The ring grows and moves with Earth because the
target is measured as a fraction of the original photograph.

<a href="docs/media/examples/picture.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/picture-still.webp">
    <img src="docs/media/examples/picture.webp" alt="Earthrise stays at 1× on the left. The right view zooms to 2× and back with a ring around Earth." width="720">
  </picture>
</a>

[Watch the zoom](docs/media/examples/picture.mp4) · [Photograph by NASA / Bill Anders](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/)

Set **Image Path** in BF Picture, turn on **Show Highlight** and choose
**Ring / Pill** with the **Electric Lime** accent. Keyframe **Zoom** from
`1` to `2` with these settings.

| Inspector controls | Values |
|---|---|
| Target X, Target Y | `0.567`, `0.516` |
| Target Width, Target Height | `0.21`, `0.21` |
| Pan X, Pan Y | `0.567`, `0.59` |

### Pick out one number in a screenshot

You can draw attention to one reading even if all you have is a screenshot.
Open the [forecast image](docs/media/forecast.png) in **BF Picture**, enable
**Show Highlight** and choose **Dim Spotlight**. The box follows the 16:00
bar from its time label to the 86% at the top.

<a href="docs/media/examples/spotlight.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/spotlight-still.webp">
    <img src="docs/media/examples/spotlight.webp" alt="The rest of the forecast dims while the 16:00 bar and its 86% value stay in view during a zoom." width="720">
  </picture>
</a>

[Watch the spotlight](docs/media/examples/spotlight.mp4) · [Picture controls](packages/design/picture.blood)

### Show the same data two ways

With the numbers available, use **BF Chart**. Switch **Orientation** to compare
horizontal bars and vertical columns. The same data and timing drive both.

<a href="docs/media/examples/chart.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/chart-still.webp">
    <img src="docs/media/examples/chart.webp" alt="The same four shot counts appear as bars and then columns. Market stays blue while the other three fade." width="720">
  </picture>
</a>

[Watch both layouts](docs/media/examples/chart.mp4) · [Chart source](packages/design/chart.blood)

Set **Title** to `Shots by scene`, **Box Width** to `840` and **Max Height**
to `514`. Paste this line into **Data**.

```text
Harbour:12;Market:31:focus;Rooftop:18;Station:24
```

Keyframe **Reveal** from `0` to `1` to grow the bars. Raise **Focus** to `1`
to dim the rows without a `focus` flag. To add a label beside the value,
change `Market:31:focus` to [`Market:31:focus:Most`](docs/media/chart.png).

In Blood, the same settings live in a [`ChartCard`](packages/design/chart.blood).

```blood
let chart = design.ChartCard {
    title: "Shots by scene"
    data_spec: "Harbour:12;Market:31:focus;Rooftop:18;Station:24"
    box_width: 840.0
    max_height: 514.0
    focus: 1.0
}
```

### Follow a phrase as the text scrolls

Paste the [opening paragraph under Generators](#generators) into **BF Passage**.
Set **Box Width** to `980`, **Max Height** to `400` and **Text Size** to `47`.
Set **Source** to `Bloodshot Fusion  /  Generators` and **Highlight Phrase** to
`keyframe its controls in the Inspector`. Animate **Highlight Wipe**, then
**Scroll**. You can retime the pause without moving a separate mask for each line.

<a href="docs/media/examples/passage.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/passage-still.webp">
    <img src="docs/media/examples/passage.webp" alt="The highlight crosses a line break and scrolls up with ‘keyframe its controls in the Inspector’." width="720">
  </picture>
</a>

[Watch the passage scroll](docs/media/examples/passage.mp4) · [Passage source](packages/design/passage.blood)

### Time three overlays independently

The photographer's name disappears while the mission label and the outline
remain. Put the name and role in **BF Speaker**. Use two **BF Note** clips,
one set to **Solid Pill Card** and one to **Camera Highlight Box**. Each has
its own **Reveal** control.

<a href="docs/media/examples/overlays.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/overlays-still.webp">
    <img src="docs/media/examples/overlays.webp" alt="The Apollo 8 label, Bill Anders credit and Earth outline appear and leave at different times." width="720">
  </picture>
</a>

[Watch the three overlays](docs/media/examples/overlays.mp4) · [Speaker source](packages/design/speaker.blood) · [Note source](packages/design/note.blood)

## Tweets

In this example post, `Market 31` is inside the quoted post. Enter it in
**Highlight Phrase**, choose **Amber Yellow** and narrow **Box Width** from `916` to
`660`. The words move to the next line with the highlight still attached.

<a href="docs/media/examples/tweet.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/tweet-still.webp">
    <img src="docs/media/examples/tweet.webp" alt="An amber highlight follows Market 31 onto a new line inside the quoted post." width="720">
  </picture>
</a>

[Watch the quote reflow](docs/media/examples/tweet.mp4) · [Tweet source](packages/design/tweet_card.blood)

To move between posts, join adjacent BF Tweet clips with
**[BF Scroll Reveal](packages/resolve_cli/templates.blood)**. They scroll
through one stationary card and you can still roll the cut between them.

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

> [!WARNING]
> The separate [`bf apply` command](packages/resolve_cli/edit.blood) defaults to
> `create_fresh: true`. It attempts to delete and recreate the named Resolve project.
> With `create_fresh: false`, it edits the currently open project and timeline.
> Leave `delete_after` off to keep the project after rendering.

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

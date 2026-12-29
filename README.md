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

[Watch the layout change · MP4](docs/media/examples/split.mp4) · [Blood source](examples/gallery/split.blood) · [Try it in Resolve](#make-room-for-a-chart)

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

Each six-second clip has its own MP4 and a Blood file that defines the shot.
The [shared renderer](examples/gallery/main.blood) draws the control strip. You can [render any example locally](#render-an-example-locally).
In the excerpts below, `f` is the frame number at 50 fps. `phase` runs from
zero to one over a range of frames and `slide` eases the same motion.

| Example | Video | Blood |
|---|---|---|
| Quote and chart | [Play](docs/media/examples/split.mp4) | [split.blood](examples/gallery/split.blood) |
| Photo zoom | [Play](docs/media/examples/picture.mp4) | [picture.blood](examples/gallery/picture.blood) |
| Screenshot spotlight | [Play](docs/media/examples/spotlight.mp4) | [spotlight.blood](examples/gallery/spotlight.blood) |
| Bars and columns | [Play](docs/media/examples/chart.mp4) | [chart.blood](examples/gallery/chart.blood) |
| Scrolling passage | [Play](docs/media/examples/passage.mp4) | [passage.blood](examples/gallery/passage.blood) |
| Three overlays | [Play](docs/media/examples/overlays.mp4) | [overlays.blood](examples/gallery/overlays.blood) |
| NASA post | [Play](docs/media/examples/tweet.mp4) | [tweet.blood](examples/gallery/tweet.blood) |

### Make room for a chart

The [opening clip](docs/media/examples/split.mp4) holds the left edge of
**BF Passage** still by moving its centre half the change in width. **BF Chart**
has its own reveal, so you can retime the entrance without touching the quote.

```blood
let narrow = slide(f, 30.0, 88.0) - slide(f, 224.0, 286.0)
let width = 1150.0 - 618.0 * narrow
let quote = design.PassageCard {
    quote_text: "The market accounts for 31 of the 85 shots."
    source_title: "Edit log", highlight_phrase: "31 of the 85 shots"
    box_width: width, text_size: 49.0
    pos_x: (width - 1150.0) / 2.0, pos_y: -53.0
}
let bars = design.ChartCard {
    title: "Shots by scene", data_spec: SHOTS
    box_width: 584.0, max_height: 370.0, pos_x: 283.0, pos_y: -53.0
    reveal: phase(f, 95.0, 148.0), focus: phase(f, 145.0, 172.0)
}
```

### Zoom in on a detail

Both copies of [Earthrise](assets/earthrise.jpg) use the same target.
In **BF Picture**, enable **Show Highlight** and choose **Ring / Pill**. Keyframe **Zoom**
on the right copy. The ring follows Earth because the target coordinates are
fractions of the original photograph.

<a href="docs/media/examples/picture.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/picture-still.webp">
    <img src="docs/media/examples/picture.webp" alt="Earthrise stays at 1× on the left. The right view zooms to 2× and back with a ring around Earth." width="720">
  </picture>
</a>

[Watch the zoom · MP4](docs/media/examples/picture.mp4) · [Blood source](examples/gallery/picture.blood) · [NASA / Bill Anders](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/)

```blood
let push = slide(f, 25.0, 142.0) - slide(f, 202.0, 286.0)
let left = design.PictureCard {
    box_width: 540.0, max_height: 540.0, pos_x: -285.0, pos_y: -53.0
    theme: 2, corners: 19.0, pan_x: 0.567, pan_y: 0.59
    highlight_on: true, highlight_style: 1, accent: 1
    target_x: 0.567, target_y: 0.516, target_w: 0.21, target_h: 0.21
}
let right = design.PictureCard { pos_x: 285.0, zoom: 1.0 + push, ..left.clone() }
```

### Pick out one number in a screenshot

You can draw attention to one reading even if all you have is a screenshot.
Open the [forecast](docs/media/forecast.png) in **BF Picture** and choose
**Dim Spotlight**. The box keeps the 16:00 bar, its time and its value together.

<a href="docs/media/examples/spotlight.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/spotlight-still.webp">
    <img src="docs/media/examples/spotlight.webp" alt="The rest of the forecast dims while the 16:00 bar and its 86% value stay in view during a zoom." width="720">
  </picture>
</a>

[Watch the spotlight · MP4](docs/media/examples/spotlight.mp4) · [Blood source](examples/gallery/spotlight.blood)

```blood
let push = slide(f, 49.0, 144.0) - slide(f, 211.0, 283.0)
let image = design.PictureCard {
    box_width: 968.0, max_height: 552.0, pos_y: -53.0, corners: 20.0, theme: 2
    zoom: 1.0 + 0.41 * push, pan_x: 0.6008, pan_y: 0.594
    highlight_on: true, highlight_style: 2, accent: 0
    target_x: 0.6008, target_y: 0.594, target_w: 0.094, target_h: 0.54
    highlight_progress: phase(f, 12.0, 45.0) - phase(f, 260.0, 297.0)
}
```

### Show the same data two ways

Switch **Orientation** in **BF Chart** to compare bars and columns.
Both use the same timing and the same **Data** field, called `SHOTS` in the examples.

```text
Harbour:12;Market:31:focus;Rooftop:18;Station:24
```

<a href="docs/media/examples/chart.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/chart-still.webp">
    <img src="docs/media/examples/chart.webp" alt="The same four shot counts appear as bars and then columns. Market stays blue while the other three fade." width="720">
  </picture>
</a>

[Watch both layouts · MP4](docs/media/examples/chart.mp4) · [Blood source](examples/gallery/chart.blood)

```blood
let vertical = f >= 150.0
let local = if vertical { f - 150.0 } else { f }
let card = design.ChartCard {
    title: "Shots by scene", data_spec: SHOTS
    orientation: if vertical { 1 } else { 0 }
    box_width: 840.0, max_height: 514.0, pos_y: -53.0
    reveal: phase(local, 4.0, 63.0), focus: phase(local, 71.0, 110.0)
}
```

**Reveal** grows the bars. **Focus** dims the rows without a `focus` flag.
To add a label beside the value, change `Market:31:focus` to
[`Market:31:focus:Most`](docs/media/chart.png).

### Follow a phrase as the text scrolls

In **BF Passage**, set **Highlight Phrase** to the words you want to emphasise.
Animate **Highlight Wipe**, then **Scroll**. You can retime the pause
without moving a separate mask for each line.

<a href="docs/media/examples/passage.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/passage-still.webp">
    <img src="docs/media/examples/passage.webp" alt="The highlight crosses a line break and scrolls up with ‘keyframe its controls in the Inspector’." width="720">
  </picture>
</a>

[Watch the passage scroll · MP4](docs/media/examples/passage.mp4) · [Blood source](examples/gallery/passage.blood)

```blood
let card = design.PassageCard {
    quote_text: "Drag a generator onto a track above your\nfootage. Each copy is a separate clip.\nTrim it on the timeline, keyframe its controls in the Inspector or open the group on the Fusion page."
    source_title: "Bloodshot Fusion  /  Generators"
    highlight_phrase: "keyframe its controls in the Inspector"
    highlight_progress: phase(f, 12.0, 80.0) - phase(f, 248.0, 299.0)
    box_width: 980.0, max_height: 400.0, pos_y: -53.0, text_size: 47.0
    scroll: scroll(f), scroll_vel: scroll(f + 0.5) - scroll(f - 0.5)
}
```

### Time three overlays independently

The photographer's name disappears while the mission label and outline
remain. Put the credit in **BF Speaker** and use two **BF Note** clips
for the pill and the outline. Each has its own **Reveal** control.

<a href="docs/media/examples/overlays.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/overlays-still.webp">
    <img src="docs/media/examples/overlays.webp" alt="The Apollo 8 label, Bill Anders credit and Earth outline appear and leave at different times." width="720">
  </picture>
</a>

[Watch the three overlays · MP4](docs/media/examples/overlays.mp4) · [Blood source](examples/gallery/overlays.blood)

```blood
let label = design.NoteOverlay {
    text: "Apollo 8", subtext: "24 Dec 1968", role: 3
    text_size: 35.0, pos_x: -460.0, pos_y: -255.0
    progress: phase(f, 4.0, 29.0) - phase(f, 256.0, 295.0)
}
let credit = design.SpeakerBadge {
    name: "Bill Anders", handle: "Photographer, NASA"
    text_size: 44.0, pos_x: -570.0, pos_y: 115.0
    progress: phase(f, 38.0, 74.0) - phase(f, 163.0, 197.0)
}
let outline = design.NoteOverlay {
    text: "Earth", role: 2, text_size: 38.0
    box_width: 284.0, box_height: 202.0, corners: 24.0, pos_x: 97.0, pos_y: -62.0
    progress: phase(f, 96.0, 132.0) - phase(f, 221.0, 253.0)
}
```

## Tweets

This is [NASA’s comparison of Apollo 17 and Artemis II](https://x.com/NASA/status/2040175881360941184)
rendered by **BF Tweet**. Both photographs stay in view when the card narrows.
The amber highlight is an editorial addition. Counts reflect the saved post.

<a href="docs/media/examples/tweet.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/examples/tweet-still.webp">
    <img src="docs/media/examples/tweet.webp" alt="NASA’s original text and two photographs of Earth stay together as Artemis II is highlighted and the post narrows." width="720">
  </picture>
</a>

[Watch the NASA post · MP4](docs/media/examples/tweet.mp4) · [Blood source](examples/gallery/tweet.blood) · [Original post](https://x.com/NASA/status/2040175881360941184)

```blood
let wipe = phase(f, 12.0, 68.0) - phase(f, 234.0, 292.0)
let narrow = slide(f, 72.0, 144.0) - slide(f, 186.0, 262.0)
let width = (708.0 - 148.0 * narrow + 0.5).floor()
let card = design.TweetCard {
    url: "https://x.com/NASA/status/2040175881360941184"
    text_size: 24.0
    box_width: width
    max_height: 590.0
    pos_y: -53.0
    highlight_phrase: "Artemis II"
    highlight_progress: wipe
    highlight_accent: 1
}
```

The [post data](examples/gallery/tweet.blood) sets `government` for the grey
badge and `pair_photos` to place two photos side by side at their original
aspect ratios. Both options default to `false`.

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

## Render an example locally

From the repository root, build the [gallery](examples/gallery/) and run it with FFmpeg on your path. Replace
`split` with any of the seven filenames above without the `.blood` extension.
The renderer writes UHD frames to stdout. FFmpeg crops the centre and encodes
the same 1080p view as the clips here.

```sh
mkdir -p build
devenv shell -- blood build gallery.main -o build/gallery
./build/gallery split | ffmpeg -f rawvideo -pixel_format bgra -video_size 3840x2160 \
  -framerate 50 -i - -vf 'crop=2560:1440,scale=1920:1080:flags=lanczos+accurate_rnd:out_color_matrix=bt709:out_range=tv' \
  -c:v libx264 -crf 14 -pix_fmt yuv420p -colorspace bt709 -movflags +faststart build/split.mp4
```

The first six examples use the repository assets. For `tweet`, put the Chirp
fonts in `type/`, the SVGs in `posts/icons/` and these three images in `posts/`.

| Filename | Source |
|---|---|
| `nasa.jpg` | [NASA account image](https://pbs.twimg.com/profile_images/1321163587679784960/0ZxKlEKB_200x200.jpg) |
| `apollo.jpg` | [Earth, Apollo 17 · NASA](https://pbs.twimg.com/media/HFApJg2XUAARgza.jpg?name=orig) |
| `artemis.jpg` | [Earth, Artemis II · NASA / Reid Wiseman](https://pbs.twimg.com/media/HFApJu1WcAA3OfN.jpg?name=orig) |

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

### Apply a timeline manifest

By default, [`bf apply --spec`](packages/resolve_cli/edit.blood) edits the open
project and timeline. Their names must match the manifest. The command stops
if you switch projects or timelines during the edit.

- Set `create_fresh` to `true` to create a new project. Pick an unused name.
  A name collision stops the command and leaves the existing project alone.
- `delete_after` defaults to `false`. It requires `create_fresh: true` and a
  render destination. Cleanup runs only after a successful render of the
  project created by that invocation.
- The two proof commands create uniquely named projects and keep them
  unless you pass `--delete-after`.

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

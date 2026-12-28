<div align="center">

# Bloodshot Fusion

**Write a graphic in [Blood](https://github.com/anomalyco/blood). Edit each copy in DaVinci Resolve.**

[Install](#install) · [Examples](#examples) · [Tweets and quotes](docs/tweets.md) · [Write a design](docs/authoring.md) · [Benchmarks](bench/README.md)

[![Earthrise, a Resolve title with a locator attached to the photograph](docs/media/earthrise.png)](docs/media/earthrise.mp4)

[Watch Earthrise in UHD](docs/media/earthrise.mp4) · [Read the Blood source](examples/earthrise.blood) · [Photograph by NASA / Bill Anders](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/)

</div>

An author writes a reusable design once. The compiler builds a Fusion title or effect with named Inspector controls. The editor can move a cue, change a number, animate a zoom or trim the clip in Resolve. Those edits live in the project. Playback needs neither the compiler nor an agent.

This is an experimental graphics library built with [Bloodshot](https://github.com/anomalyco/bloodshot). It supports the 2D operations below. It cannot translate arbitrary Bloodshot films or automatically accelerate existing Fusion graphs.

## Install

The [ready-made kits](kits) target **Resolve Studio 21.2.1 on Apple silicon, UHD 25p, DaVinci Wide Gamut / Intermediate** with Rec.709 Gamma 2.4 output. Other project settings can change timing or colour.

1. The stock Forecast and Earthrise titles use [League Spartan ExtraBold](assets/LeagueSpartan-ExtraBold.ttf). Install it with Font Book. Their GPU versions include the glyphs they need. The Typeset title uses Helvetica Neue.
2. With Resolve closed, run the following from the repository root. No compiler is needed.

```sh
./scripts/fusion install kits/Earthrise
./scripts/fusion install kits/Forecast
./scripts/fusion install kits/Forecast --gpu
./scripts/fusion install kits/Passage
./scripts/fusion install kits/Typeset
./scripts/fusion install kits/Twitter
./scripts/fusion install kits/Twitter --gpu
```

3. Open Resolve. In **Edit → Effects → Titles**, search for **BF Forecast**. Drag it above footage, extend it to 13 seconds, then change **08:00 (%)** under Values. The number and bar move together. Move **Focus at (s)** earlier to bring the three selected columns forward. For a five-second title, move it to 2 seconds.
4. To compare, place **BF Forecast GPU** at the same time on another track. Toggle the top track. Both expose the design controls. For direct node editing, expand the stock group on the Fusion page.

The installer copies the selected package into the user's Resolve Fusion/Templates folder. The GPU option also installs a generated operator under Fusion/Fuses. It refuses to overwrite different versions. Keep any packages and Fuses referenced by active projects installed on every editing machine.

## Examples

| Design | Use it for | What stays editable |
| --- | --- | --- |
| [Twitter](examples/tweet.blood) | A real capture with its quoted original | Reading order, scrolling, pinned author, picture, views, Community Note and placement |
| [Typeset](examples/typeset.blood) | An authored quotation in native Text+ | Both names, handles, initials and texts. The card fits the wrapped lines |
| [Forecast](examples/forecast.blood) | A series that narrows to a few observations | Heading, station, date, labels, values, focus time |
| [Earthrise](examples/earthrise.blood) | A detail in a real photograph | Headline, move time, zoom, media. The locator follows the photograph |
| [Passage](examples/passage.blood) | Reading from an actual still clip | Reading range, first hold, travel time, size, position, background opacity and underline |

[![Nine values before focus](docs/media/forecast.png)](docs/media/forecast-stock.mp4)
[![Three retained values](docs/media/focus.png)](docs/media/forecast-gpu.mp4)

[Stock video](docs/media/forecast-stock.mp4) · [GPU video](docs/media/forecast-gpu.mp4)

**Passage is an effect.** Put a screenshot on the timeline and attach BF Passage to that clip. Select the same full-resolution Media Pool item in Source, or use the [one-time binding helper](docs/authoring.md#use-a-real-clip). This preserves the screenshot thumbnail, including on tall documents that Resolve would otherwise crop before Fusion receives them. A new passage uses the same installed effect.

### Tweets and quotes

Use **BF Twitter** for a real post. It displays the original browser pixels, including the avatar, type, icons, quote border and nested preview. The full quoted original can be a second Media Pool still. You can scroll from one reading position to another without retyping the post.

At 100% in UHD, windows that fit the available space use one source pixel per output pixel. Larger windows scale down. [Placement, controls and pixel comparison](docs/tweets.md) cover both the stock and GPU implementations. The separate [Typeset](examples/typeset.blood) title is for text you write yourself.

## How fast?

On an M4, the installed Forecast GPU title rendered 322 UHD frames into a downstream Fusion operator **17.8× faster** than our stock Shapes version, median of four paired runs. The chart spends most of its time still. During the 26 moving frames the median was **5.5×**. Edits through to a verified PNG were **2.0×** faster. One separate chart-only H.264 export took **7.44 s versus 23.46 s**.

The GPU operator groups marks by screen tile, draws type from a distance field and reuses an unchanged image on holds. It trades direct access to every mark for the controls the design publishes. Text rasterisation differs slightly. [See the method, full timing spread, images and rerun instructions](bench/README.md).

## Build a design

```sh
./scripts/fusion setup
./scripts/fusion build examples/earthrise.blood
./scripts/fusion install build/Earthrise --gpu
```

Setup fetches a [pinned Bloodshot checkout](https://github.com/anomalyco/bloodshot/tree/a08a238ef37841e9a03dfda31c40f7a56df5bb70) and its Blood 0.0.23 toolchain. Building uses Git, the macOS command line tools and Python 3 for packaging. Blood handles scene construction, validation and generation of the Fusion graph and GPU code. Use a distinct scene ID for a new design.

```blood
let at = s.slider("Start", label: "Move at (s)", initial: 1.4, low: 0.0, high: 8.0)
let zoom = s.slider("Zoom", label: "Push in (%)", initial: 24.0, low: 0.0, high: 50.0)
let push = s.cue("Push", at: at, duration: 4.0)
let scale = n(0.38).plus(push.times(zoom).times(n(0.0038)))
```

In [Earthrise](examples/earthrise.blood), the image and corners use that scale. Keyframe **Push in (%)** on the placed title and the corners stay on the Earth. [Authoring guide](docs/authoring.md) covers coordinates, media, timing, validation, versioning and single-field revisions.

## Assets

[League Spartan](https://github.com/theleagueof/league-spartan) and its bundled atlas are distributed with the [SIL Open Font License](assets/OFL.txt). The [Apollo 8 image](https://science.nasa.gov/resource/apollo-8s-iconic-earthrise/) is credited to NASA / Bill Anders and used for an educational example under the [NASA media guidelines](https://www.nasa.gov/nasa-brand-center/images-and-media/). NASA does not endorse this project. Forecast uses illustrative data.

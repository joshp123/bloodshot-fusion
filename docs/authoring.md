# From a Blood file to a Resolve clip

| Change | Where it belongs |
| --- | --- |
| New number, headline, time or keyframe | Inspector on the existing clip |
| Different screenshot with the same treatment | Put the new still on the timeline and bind the same effect to it |
| New framing, art direction, exposed controls or choreography | A new Blood design, compiled once |
| Drawing or projection the library cannot express | A change to the library |

A design produces **defaults**. A placed instance belongs to Resolve. Editing a control does not rewrite a Blood file. Rebuilding the design does not migrate existing edits. For a structural change, install a separately named version and compare it on a spare track before replacing anything.

## Use a real clip

[Passage](../examples/passage.blood) is a native effect. Its package contains zero screenshots. A clip carries the original source, the frame, background and optional emphasis. A cut moves them together. They work with no separate background track. Reduce Background opacity to put the captured material over a camera.

Resolve can pass a scaled, cropped timeline frame into an Edit effect. Binding the original Media Pool item separately lets the effect see all the pixels in a tall document. Bind once per clip. If replacing the underlying still later, reselect the matching original in Source and check the range. A relink under the same media ID can also change the pixels.

### Example using the bundled photograph

Install [BF Passage](../kits/Passage), import [earthrise.jpg](../assets/earthrise.jpg) into the Media Pool, then place it on an empty track for six seconds at 25p. With a Resolve scripting connection named `resolve`, give the helper that specific timeline item. Run from the repository root or add the checkout to the Python path.

```python
from tools.revise import attach, revise

project = resolve.GetProjectManager().GetCurrentProject()
timeline = project.GetCurrentTimeline()
clip, = timeline.GetItemListInTrack("video", 1)  # This example has one still on V1.
attach(resolve, clip, first=700, last=1300, rows=1080,
       hold=1.4, travel=1.2, underline=(1422, 1982, 1767))
```

The view starts at row 700 and scrolls down 600 source pixels. The three underline coordinates are left, right and baseline, measured from the top left of the original. The line travels with the picture. Leave out `last` to hold one excerpt. Omit `underline` to show the source without marking it.

Select the clip on the Edit page and adjust **First hold (s)** or **Size (%)**. To revise one field from a script later, use the same clip.

```python
revise(clip, "Hold", 2.4)
```

The [helper](../tools/revise.py) checks for connected or keyframed fields before writing. It refuses to attach a second Fusion effect over an existing effect. For the shipped Passage recipe, it also rejects source rectangles outside the still and scrolls that cannot land before the clip ends. It does not choose reading time, check caption collisions or detect a new file under an unchanged Media Pool ID. Manual Inspector edits remain under the editor's control.

For another generated source design, use `bind(resolve, clip, "BF DesignName", **fields)` with its published IDs. This is the lower-level placement call without Passage-specific checks. For an existing Forecast title, `revise(clip, "Sample2", 44)` moves the bar and its number. For Earthrise, `revise(clip, "Start", 3.65)` retimes the move while leaving any animation on Zoom in place.

## Write a design

Copy [Earthrise](../examples/earthrise.blood) or [Forecast](../examples/forecast.blood). Keep the namespace and entry point. Give the scene a distinct alphanumeric ID beginning with a letter. Start with fixed art and expose controls for changes you expect in the edit.

```sh
./scripts/fusion setup
./scripts/fusion build path/to/my-design.blood path/to/art
```

The second argument is optional and defaults to the repository's assets directory. Setup puts its private checkout in `.build`. Set `BF_CACHE` for both commands to put that checkout elsewhere. The build takes one trusted Blood source file and produces a kit in `build/<ID>`. It compiles and executes the design locally. Only build trusted code.

| Operation | Meaning |
| --- | --- |
| [slider, words](../src/scene.blood) | Publish a number or string with a stable ID and human-readable Inspector name |
| [cue, transition](../src/scene.blood) | Share eased progress from 0 to 1. Cue uses a fixed duration. Transition accepts a live duration |
| [box, label](../src/scene.blood) | Draw a rectangle by centre and size, or type by horizontal centre and baseline |
| [image](../src/media.blood) | Bundle reusable artwork. Its crop in original pixels moves with the plate. Its clip stays fixed on screen |
| [source](../src/source.blood) | Fit a moving window of a Media Pool original into an area on the canvas. Return the transform for attached marks |
| [tweet](tweets.md) | Build a native Text+ title or an effect that lays out sections from a post and its quoted original |
| [rule, underline, brackets, columns](../src/composition.blood) | Compose the drawing operations into larger pieces |

The picture is 960 × 540 design units with the origin at top left. One design unit spans four UHD pixels. `Plate.x` and `Plate.y` project source coordinates through the same pan and zoom used by the photo. The `Projection` returned by `s.source` does the same for live frame dimensions and reading positions. Use these coordinates for emphasis instead of duplicating a second animation. The compositor stacks packaged images first, then the live still, then the marks in declaration order. Each packaged still is sampled at source frame zero. Rolling a cut earlier can take local Fusion time below zero, outside even a looping Loader's range. The fixed source time keeps the artwork visible through that edit.

### Before opening Resolve

The compiler uses Bloodshot to decode packaged pictures and check their stated dimensions. It rejects invalid crops and viewports. It tests a requested easing curve against its cubic representation at 101 points and refuses to approximate unsupported eases silently. Designs using the GPU font atlas check its glyph set and measure initial text where a slot width and size are supplied. A later text change may still overflow. Inspect the longest likely labels, the first and last frame of motion, and the finished sequence with captions.

### Choosing an output

- **Stock.** Each shape and text line is a native Fusion tool. Forecast and Earthrise use one shared Shapes render plus native media processing. Typeset uses Text+ and masks. Put `stock_only: true` in the scene to use another installed `font` and `style`. The chosen font must cover the text. Passage and Typeset always use this path.
- **GPU.** A design-specific Fuse batches the drawing operations. For Tweet it projects the visible source bands in one pass. The image loaders, masks and merges remain native. A new GPU design needs its corresponding Fuse installed once on each machine. Each new clip of that design reuses it. The bundled atlas covers printable ASCII and selected punctuation and symbols. The code limits a frame to 512 marks and 512 drawable glyphs, with up to 16 marks per 30 × 30 tile. Test dense compositions at their busiest frame.

The kits use 25 fps. For a different integer timebase, compile a new design with e.g. `Scene { id: "Field50", fps: 50 }`. The rate is a build parameter, so use a matching timeline. The supplied Passage helper's landing check assumes 25p. Only the packaged 25p examples have been tested end to end.

### Rebuilding the font

Forecast GPU and Earthrise GPU include the atlas. To regenerate it on macOS, run `python3 tools/font.py` and rebuild the designs. The [generator](../tools/atlas.c) reads CoreText outlines, generates the RGB distance field and checks sample points against the outlines. With the bundled font it flags isolated subpixel discrepancies on 14 of 107 glyphs, including several digits. The atlas is a rendering approximation. Use the stock text path for font fidelity or unsupported scripts.

## How it works

The [Blood entry point](../src/main.blood) evaluates the design once. [Stock](../src/stock.blood) writes a GroupOperator, InstanceInputs, live expressions and individual tools. [GPU](../src/gpu.blood) generates the matching controls and draw calls for the [drawing kernel](../gpu/Canvas.fuse.in) or [source compositor](../gpu/Bands.fuse.in). The [packager](../scripts/build.py) wraps those outputs and only the referenced assets in DRFX archives. It makes no artistic or timing decisions.

For Earthrise we trimmed both variants, added a marker, keyed Zoom at three frames, changed Start, exported a project and reopened it. Both kept the marker, trim, changed time and keys. A later key changed the picture and restoring its value restored the same pixels. The scripting helper also declined a write to the animated field. These checks cover named controls on these designs, not arbitrary graph rewrites.

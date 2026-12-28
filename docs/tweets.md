# Twitter and quoted posts

Use the [Twitter effect](../kits/Twitter) when the evidence is a real post. The source of the type, spacing, avatar, badges and nested quote is the browser capture itself. The [Blood design](../examples/tweet.blood) specifies the viewing area, background and placement. Each Resolve clip owns its reading order, timing and visibility choices.

## Install

```sh
./scripts/fusion install kits/Twitter
# Optional GPU version
./scripts/fusion install kits/Twitter --gpu
```

Restart Resolve. These kits target Resolve Studio on Apple silicon, 3840 × 2160 at 25p, DaVinci Wide Gamut / Intermediate with Rec.709 Gamma 2.4 output. BF Twitter uses stock Fusion nodes. BF Twitter GPU needs the bundled operator on each machine during playback.

The older BF Tweet package has a different Inspector and remains available for existing projects. The new effect has its own name so that installing it leaves prior clips and operators alone. The [Typeset title](../examples/typeset.blood) uses editable Text+ for original writing. Its typography and monograms are illustrative.

## Use a real post

Keep the full, lossless PNG of the individual post. Let the browser finish loading the font, avatars and media before capture. Keep surrounding navigation out of the picture. If the post quotes another post, also capture that original separately. The preview inside a quoted post is often truncated.

Import the captures into the Media Pool. Put the appropriate source still on the timeline. Run the [placement helper](../tools/tweet.py) once per fresh clip from a Python environment with the repository on its import path. The timelines keep real filmstrip thumbnails. Dropping an unbound template on a clip alone does not supply its source dimensions and reading stops.

### With measured capture data

```python
from tools.tweet import attach_capture, inspect_tweet, change_tweet

attach_capture(resolve, clip, "captures/post.json",
               quoted_item=quoted_original,
               Show="Quote first, then tweet", Place="Right",
               Background="Over camera", Hold=2.4, Travel=1.24, Views=False)

before = inspect_tweet(clip)
after = change_tweet(clip, "Hold", 3.2, expected=before)
```

Here `resolve` is the scripting connection, `clip` is a timeline item carrying the post, and `quoted_original` is the quoted post's Media Pool item. For a clip carrying the quoted original, supply the parent as `post_item`. Leave `quoted_item` out on a single post.

The helper accepts a local capture directory. It does not retrieve posts, sign in, modify the images or require a browser during editing. The fields in each `post.json` record describe the capture.

- `file`, a PNG filename beside the manifest, and `width` and `height` in original pixels.
- `header` and `body`, then whichever of `picture`, `quote` and `note` are present, in displayed order. Each number is the **exclusive bottom row** of the section, counted from the top of the original PNG. The remainder is the timestamp and engagement footer.
- Optional `lines`, increasing row numbers in the white space after lines of body text, ending at `body`. These let the helper choose whole-line reading stops.
- Optional `quoted`, a second record with its own image. Its `url` must match the parent's `quoteUrl`.

The binding checks the file, dimensions and direct quote link. A new picture or relink can change the layout. After replacing a source, verify both Media Pool links before export. A replacement under an unchanged ID and dimensions can still contain different pixels.

### With explicit reading stops

For a design with measured positions, supply the section boundaries directly. These are illustrative coordinates for two different captures.

```python
from tools.tweet import Reading, Tweet, attach_tweet

post = Tweet(header=150, body=1120, quote=2030,
             reading=Reading(first_end=1120, last_start=930), preview_top=930)
original = Tweet(header=150, body=1940,
                 reading=Reading(first_end=1070, last_start=870))

attach_tweet(resolve, clip, post, quoted=(quoted_original, original),
             Show="Tweet first, then quote", Place="Right", Views=False)
```

The first window starts at row zero. The last window starts at `last_start` and finishes at `last_end` or the visible bottom. The quote reveal starts at `preview_top`, which can include a line of context above the embedded quote. Place boundaries in white space. The helper validates the ranges but cannot tell where a sentence ends. Pass `effect="BF Twitter GPU"` for the accelerated path.

## Edit in Resolve

On the Edit page, select the still and open **Inspector → Effects → BF Twitter**. No rebuild or agent is needed for ordinary edits.

| Show | Behaviour |
| --- | --- |
| Fit tweet with quote | Fit the post and the inline quote as captured |
| Tweet only | Hide the quote, closing the gap before any visible footer |
| Quote first, then tweet | Begin on the embedded preview and move back to the post |
| Scroll quoted original | Read the linked original using its own two stops |
| Fit quoted original | Fit the complete linked capture |
| Tweet first, then quote | Reverse the quote-first move |
| Scroll tweet | Move through the author's own text |
| Scroll to picture | Move from the text to its attached picture |

**First hold** and **Scroll time** are seconds. Set **Placement** to Centre, Left or Right independently of **Background**. **Pin author** keeps the byline in place while reading the body or moving to the picture. **Picture**, **Community Note** and **Views and stats** collapse their own sections when hidden. Preserve context when choosing what to show. The source image remains intact. For video, the effect handles the poster and a normal timeline clip handles playback.

The generic Inspector has a common set of controls. Only use options supported by the source. `inspect_tweet(clip)["choices"]` lists applicable views. `change_tweet` checks the previous snapshot and declines an edit if the clip changed or the control has animation. Inspect again if the editor made a change. For independent timing, use adjacent clips of the same effect and roll their shared edit.

## Check the pixels

At 100% the effect caps the source scale at 1:1 in UHD. It aligns the left and top edges to whole pixels on both holds and interpolates smoothly in between. If the source is too large to fit, it scales down to preserve the entire reading window. Choose shorter reading windows to retain the original scale. Fit modes, smaller sizes, travelling frames, colour conversions and lossy video compression can all change pixels.

Compare the displayed rectangle with its original rows using the [pixel comparison](../bench/compare_window.py) and Pillow. Use a full-resolution PNG exported from Resolve at a stationary frame, before video encoding. In this example the top left of the post is at output pixel (1000, 200).

```sh
python3 bench/compare_window.py source.png frame.png --rows 0 1120 --at 1000 200
```

The comparison checks the full width of the specified rows without resizing, automatic alignment, masking, or a numerical tolerance. It returns a nonzero exit status if any decoded RGB value differs.

# Tweets and quotes

**BF Typeset** is a title for editable copy. **BF Tweet** is an Edit effect for an original capture. Both use the [same Blood operation](../src/tweet.blood). The choice depends on what the editor needs to change.

## Write in Text+

```sh
./scripts/fusion install kits/Typeset
```

Restart Resolve. Drag **BF Typeset** from Titles. In the Inspector, edit **Tweet** and **Quote** separately, then choose which parts to show. The title uses stock Text+, masks and merges. It measures the rendered bounds to place the quote and resize the card as lines wrap. A short name and a few lines of copy work best. Long handles, very long text and unsupported glyphs can overflow.

[![Native text layout with sample data](media/typeset.png)](../examples/typeset.blood)

The [example](../examples/typeset.blood) uses fictional accounts. The title represents authored text, with initials for avatars. It makes no claim that a real account posted or verified the text.

## Use a real post

```sh
./scripts/fusion install kits/Tweet
# Optional GPU version, with its own Fuse
./scripts/fusion install kits/Tweet --gpu
```

Restart Resolve and put a full-resolution, light-background capture on the timeline. Keep the surrounding site navigation out of the picture. Import the original quoted post separately when the inline preview is incomplete. Put it in the Media Pool without adding another timeline layer.

The [placement helper](../tools/tweet.py) binds the untouched still and its section boundaries. It needs a Resolve scripting connection and an existing timeline item. It does not sign in to a service, fetch posts or guess where a quote begins. Measure the actual capture, including any padding. The following numbers illustrate two hypothetical captures.

```python
from tools.tweet import Tweet, attach_tweet, check_tweet

# Main capture, 1200 x 1700. The quote ends at row 1500.
tweet = Tweet(header=160, body=800, quote=1500, excerpt=(160, 510))
# Full quoted capture, 1200 x 1050. Footer starts at row 900.
original = Tweet(header=160, body=900)

attach_tweet(resolve, clip, tweet, quoted=(original_item, original),
             Show="Quote first", View="Excerpt", Place="Right",
             Background="Over camera", Hold=1.6, Travel=0.8, Views=0)
```

Run this once on a fresh still from the repository root with the checkout on the Python path. For acceleration, add `effect="BF Tweet GPU"` to the same call. Choose the renderer when placing the clip. Both versions use the same timeline controls. Applying the empty effect alone leaves the per-post geometry unbound.

### Reading from source pixels

Each number is an **exclusive bottom row**, measured down from the top of the original file. Provide the sections that exist in their displayed order. The width and height come from the Media Pool.

| Field | Includes |
| --- | --- |
| `header` | Avatar, name, handle and any badges |
| `body` | The author's text |
| `picture` | Optional still or video poster |
| `quote` | Optional embedded post, including its border |
| `note` | Optional Community Note and its explanation |
| Remainder | Date, views and engagement footer |

For example, `Tweet(header=140, body=380, picture=910, quote=1290)` gives the picture rows 380–909 and the quote rows 910–1289. Hiding the picture moves the quote up by 530 source pixels. The values stay with the effect. Do not cut through letters, rounded corners or shadows. When a capture has no footer, end the final section at the image height.

An optional `excerpt=(top, bottom)` selects a complete passage in the body while retaining the author. If a quoted preview contains a second nested post, `omit_in_quote=(top, bottom)` can remove a continuous range **in Excerpt mode only**. Preserve the visible truncation mark and the original bottom edge. Leave enough context for the quotation to make sense. The helper validates ranges, not their meaning or the source's authenticity.

### Edit on the timeline

| Inspector action | Result |
| --- | --- |
| Show → Tweet with quote | Keep the inline relationship |
| Show → Tweet only | Collapse the quoted section |
| Show → Quote first | Start on the inline quote, then reveal the author's post |
| Show → Quote only | Use the linked original if supplied, otherwise the embedded preview |
| Reading → Fit, Scroll or Excerpt | Fit the whole stack, travel through it, or use the selected passage |
| Picture, Community note, Views | Show or collapse the available parts of the main capture |
| Placement, Background, Size | Change framing independently of which parts are shown |
| First hold, Move | Change when motion starts and its duration in seconds |

For independent timing, use adjacent clips of the same effect and roll their boundary. Source images sample the current composition start, so the first frame follows a head trim. Video playback belongs on an ordinary video clip. The effect handles the poster only.

**After replacing media**, the effect can still reference the old originals. Check the Source page and use `check_tweet(clip, tweet, quoted=(original_item, original))` before an automated revision or export. It compares both Media Pool links and stored layout. It cannot detect a file relinked under the same ID with unchanged dimensions. For a different post, use a fresh still with its own measured layout.

### Rendering

The [Blood design](../examples/tweet.blood) sets the size, margins, caption clearance and background. The native graph uses individual masks and merges, all available on the Fusion page. The [GPU operator](../gpu/Bands.fuse.in) gets the same ordered bands, maps each output row to its original and samples one image per frame. It reuses an unchanged result during holds. Its filter can produce slightly different edges.

Use the stock graph for access to every component. Keep the generated Fuse installed on every editing machine for GPU projects. The kits target UHD 25p, Resolve Studio on Apple silicon and the colour settings in the [installation guide](../README.md#install). Neither path needs Blood running after placement.

# Pixel-perfect Tweets in DaVinci Resolve

**BF Tweet** frames authentic desktop `x.com` captures (original typography, TwitterChirp kerning, avatars, badges, emoji, borders, pictures, Community Notes, and nested quote cards) inside one native Resolve Edit effect with zero Python and zero text approximation.

## Layout geometry

`x.com` caps its desktop post column at **600 CSS px** (566 px article + 14 px padding on each side = **594 CSS px**). Capturing at two integer device pixel ratios matches broadcast legibility on 4K 16:9 without subpixel resampling:

- **Centred hero (`desktop-4x.png`):** `594 x 4 = 2376 px` wide (61.9% of UHD width, ~46-50 characters per line). Selected automatically when **Placement = Centre**.
- **Beside camera (`desktop-3x.png`):** `594 x 3 = 1782 px` wide (46.4% of UHD width). Selected automatically when **Placement = Left** or **Right**.

Both Stock (`BF Tweet`) and GPU (`BF Tweet GPU`) bind up to four Media Pool stills (`Original` 3x, `OriginalWide` 4x, `Quoted` 3x, `QuotedWide` 4x) and switch cleanly between 3x and 4x as you change Placement in the Inspector.

## Workflow

### 1. Capture from URL (pure Blood CDP)

Connect to a Chromium instance with remote debugging enabled (default `http://127.0.0.1:9333`):

```sh
./build/bloodshot-fusion tweet-capture "https://x.com/user/status/1234567890" -o captures/post
```

In a single session, `tweet-capture`:
1. Verifies the canonical status URL, waits for `TwitterChirp` fonts and all images (`complete && naturalWidth > 0 && opacity === 1`), and rejects truncated or collapsed bodies (`Show more`).
2. Measures exact pixel boundaries for `header`, `body`, `picture`, `quote`, `note`, footer, and individual text lines.
3. Captures `desktop-3x.png` (`1782 px`) and `desktop-4x.png` (`2376 px`).
4. Freezes the live DOM, active CSS rules, `@font-face` woff2 bytes, and image bytes into `snapshot.html`, loads it offline with network blocked, and requires **0/255 max RGB delta** against the live desktop capture.
5. Recursively captures any direct quoted tweet into `quoted/tweet.json`.

### 2. Shift-left preflight

Before opening Resolve, validate pace, vertical fit, and reading stops:

```sh
./build/bloodshot-fusion tweet-preflight captures/post/tweet.json --duration-frames 200
```

Preflight emits:
- `recommended_show`: defaults to `Whole tweet` when the post fits comfortably, `Quote first, then tweet` for quote replies, or `Reading stops` for long posts.
- `effective_wpm` and `recommended_min_seconds` (checked against the 160-180 wpm spoken-reading budget and 220 wpm warning cap).
- Exact `fusion_inputs` (`FSourceWidth`, `FWideWidth`, `FHeaderEnd`, `FBodyEnd`, `FPictureEnd`, `FQuoteEnd`, `FNoteEnd`, `FSourceHeight`, `FStopTop1..8`, `FStopBot1..8`, linked quote fields) and `media_files` paths ready to bind in Resolve via Resolve MCP.

### 3. Deterministic offline reflow

Need a narrower column (e.g. for a split layout or vertical cut) without revisiting `x.com` or drifting engagement counts? Re-render directly from the verified `snapshot.html` with network blocked:

```sh
./build/bloodshot-fusion tweet-reflow captures/post/tweet.json --css-width 460 --dpr 3 --out-name side-460
```

### 4. Edit natively in Resolve

Import the PNGs into the Media Pool, place `desktop-3x.png` on the timeline (preserving the real filmstrip thumbnail), apply **BF Tweet** or **BF Tweet GPU**, bind the Media Pool items (`Original`, `OriginalWide`, `Quoted`, `QuotedWide`), and write the preflight `F*` layout constants onto `Fields` (Stock) or `Canvas` (GPU).

Once placed, the clip owns all editorial choices in **Inspector -> Effects**:

| Control | Behaviour |
| --- | --- |
| **Show** | `Whole tweet`, `Tweet only`, `Quote first, then tweet`, `Tweet first, then quote`, `Quoted original`, `Scroll quoted original`, `Scroll tweet`, `Scroll to picture`, `Reading stops` |
| **Reading stop** | Keyframeable `1..8` selector in `Reading stops` mode; eases smoothly between precomputed line-aligned windows |
| **First hold (s)** / **Scroll time (s)** | Timing for two-stop reveals and scrolls |
| **Picture** / **Community Note** / **Views and stats** | Collapse their band and rebase all reading stops seamlessly in every mode |
| **Pin author** | Keeps the author header pinned while scrolling body text or stepping through stops |
| **Placement** | `Centre` (auto-selects 4x), `Left` (3x), `Right` (3x) |
| **Background** | `Over camera` (transparent alpha, tight GPU DoD) or `Blue` (pre-linearised DWG solid) |
| **Size (%)** | Scales the card cleanly without revealing adjacent clipped bands |

All timeline `MediaIn` stills are wrapped in `TimeStretcher(SourceTime = comp.RenderStart)` so head trims and rolls never produce black frames.

## Exact pixel verification

Export a full-resolution UHD PNG from Resolve on any stationary 1:1 frame and verify zero pixel drift against the original Chrome capture:

```sh
./build/bloodshot-fusion verify-pixels \
  --source captures/post/desktop-3x.png \
  --frame exported-uhd.png \
  --row-start 1160 --row-end 1950 --at-x 1922 --at-y 387
```

Both `BF Tweet` and `BF Tweet GPU` pass with `mismatched_pixels: 0, max_delta: 0, mean_abs_rgb: 0.0` on verified 3x (`1782 px`) and 4x (`2376 px`) stationary holds.

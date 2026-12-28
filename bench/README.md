<!-- Written by AI on 2026.12.28 by GPT-6.3 Astra. -->

# How fast is Forecast inside Fusion?

A 12.88-second title shows nine values, fades six out and spreads the remaining three across the frame. [One Blood file](../examples/forecast.blood) supplies the positions, text, colours and movement for both versions. Both render inside Resolve Studio 21.2.1 on an Apple M4 with 16 GB, at 3840 × 2160, 25p, DaVinci Wide Gamut / Intermediate, Rec.709 Gamma 2.4 output, render cache off.

## Results

The control is an editable Shapes graph from the same compiler, using sText, sRectangle, sMerge and one sRender. It is a useful stock implementation. An expert could hand-optimise a different graph. This test says nothing about a particular third-party title, standalone Bloodshot, or the speed of the Edit page viewer.

| Installed titles | Stock | GPU | Speedup |
| --- | ---: | ---: | ---: |
| 322 frames, including holds | 31.05 s | 1.63 s | **17.81×** |
| 26 moving frames, 136–161 inclusive | 2.70 s | 0.49 s | **5.51×** |
| Edit to a matching UHD PNG | 609 ms | 299 ms | **2.04×** |

Render times are the medians of four runs per path. Speedup is the median of the four **paired ratios**, so dividing the two median times gives a different number. Edit times are the medians of 18 edits each, and the edit speedup divides those medians. Startup, template installation, compilation, timeline creation and transfer to a physical display are outside the clock.

| Run | First | Stock | GPU | Ratio |
| --- | --- | ---: | ---: | ---: |
| 1 | GPU | 32.182 s | 2.126 s | 15.14× |
| 2 | Stock | 28.109 s | 1.655 s | 16.99× |
| 3 | Stock | 29.909 s | 1.605 s | 18.63× |
| 4 | GPU | 64.675 s | 1.532 s | 42.22× |

The machine was shared and the last stock run was slow. The [first session](imported) imported the same graphs directly. It measured **16.84×** over 322 frames, **3.36×** during motion and **1.78×** for edits. That session also ran a single graphics-only H.264 export per path, GPU first, 65,000 Kb/s, no audio. Deliver took **7.439 s GPU and 23.455 s stock (3.15×)** from start to completion, polling every 100 ms. That export timing has one observation per path.

## Why the times differ

The stock version evaluates each mark using native nodes. The generated Fuse lays out boxes and letter runs once per changed state. It bins them into 30 × 30 design-unit tiles and evaluates the marks touching each tile in a GPU kernel. A precomputed multi-channel distance field supplies glyph edges. When all control values, evaluated cues, placement, atlas and render settings match, the operator can reuse its last image. Moving the playhead through a hold still asks the operator for every frame.

Only 26 of the 322 frames advance the fade or reframe. Reuse matters here. An animation with changing values on every frame is a different workload. Export also pays for Resolve's output pipeline and encoding.

## Reproduce

On macOS, install the [font](../assets/LeagueSpartan-ExtraBold.ttf), clone this repository and run these commands from its root before starting Resolve.

```sh
./scripts/fusion install kits/Forecast
./scripts/fusion install kits/Forecast --gpu
python3 bench/compare.py install
```

Open a fresh Resolve Studio session in a local library with local scripting enabled and render cache off. Keep the session free for the run. The script creates and removes a uniquely named scratch project. It leaves timing files in the printed directory under the user's Library/Caches/BloodshotFusionBench.

```sh
python3 bench/compare.py run
```

The optional BFRead probe is only for timing. To remove it after quitting Resolve, remove BFRead.fuse from the user Fusion/Fuses folder. To recalculate the committed results without Resolve or the probe, run `python3 bench/compare.py report`.

### What the probe measures

The [downstream Fuse](BFRead.fuse.in) requests each complete UHD input frame, checks alpha inside and outside the graphic, and reads a grid of pixels on the CPU. The output log records frame number, image request time in ms, request plus inspection time in ms and a pixel sum. Its last line records wall seconds for the entire loop. The motion number sums the third column over the transition. The probe does not copy every pixel into Python. The 08:00 input changes from 19 to 23, 31, 53 and back to 19 across the four runs.

The [edit test](compare.py) times a published field write through the first correct PNG from Resolve. It first captures stable images for both alternatives, checks they differ and then alternates them three times each. It changes the 08:00 value at frame 207, the transition time at 146 and the headline at 88. This includes PNG encoding and the scripting interface. All 36 [recorded edits](measurements/edits.json) returned the expected frame on their first read.

### Look at the output

Compare the [stock render](../docs/media/forecast-stock.mp4) with the [GPU render](../docs/media/forecast-gpu.mp4). With a recent OpenCV Python build including FFmpeg, `python3 bench/pictures.py` compares every decoded frame. The mean absolute RGB channel difference was 0.606 on a 0–255 scale. The largest frame mean was 1.255 at frame 137. Text edges, spacing and compression differ. A whole-frame average can hide those differences and cannot establish aesthetic quality.

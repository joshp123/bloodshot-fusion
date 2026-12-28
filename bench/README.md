# Benchmarks

All measurements were taken inside **DaVinci Resolve Studio 21.2.1 on Apple M4 (16 GB)** at **3840 x 2160, 25p, DaVinci WG / DaVinci Intermediate -> Rec.709 Gamma 2.4**, with **Render Cache OFF**.

Every run compares our **DAG-inlined Stock compiler** against our **DoD + `IMG_DeferAlloc` GPU Fuses**, generated from the same Blood design, using a DoD-preserving downstream Fusion probe (`bench/BFRead.fuse.in`, `REG_SupportsDoD = true`, `INP_AcceptsDoD = true`) that evaluates all 125 frames inside Fusion and verifies non-zero pixels strictly inside each frame's `DataWindow`. Controls are mutated between runs and run order alternates (GPU-first / Stock-first).

## Summary (125 UHD frames, alternating paired runs)

| Workload | Stock median | GPU median | Median paired speedup | Moving-frame speedup | GPU DoD |
| --- | ---: | ---: | ---: | ---: | --- |
| **BF Tweet** side-by-side over camera (Quote -> Tweet scroll, 3x `1782 px`) | 47.28 s | 1.99 s | **24.38x** | **15.59x** | `1790x842..1148` |
| **BF Tweet** centred Blue + Pin author + 4 keyframed stops (4x `2376x5864`) | 69.76 s | 16.75 s | **5.08x** | **3.65x** | `3840x2160` (opaque Blue) |
| **BF Forecast** 9-to-3 bar chart (League Spartan vs 16-bit MTSDF) | 6.76 s | 1.13 s | **5.98x** | **2.16x** | `3669x1997` |

Note that the Stock baseline here is already **~22x faster** than uninlined Fusion `Beats.*` expression graphs (inlining 174 `Beats.*` cross-references into flat local Lua reduced a 579-frame stock tweet export from 1,471.4 s to 66.2 s with 0/255 pixel difference).

## Raw paired runs

### 1. BF Tweet — side-by-side over camera (4 alternating runs, 125 frames, motion frames 48..77)

| Run | First | Stock total | GPU total | Total speedup | Stock motion | GPU motion | Motion speedup | GPU hold median |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | GPU | 31.71 s | 1.05 s | 30.18x | 8.11 s | 0.39 s | 21.03x | 6.68 ms |
| 2 | Stock | 50.95 s | 5.22 s | 9.76x | 8.82 s | 1.78 s | 4.94x | 15.49 ms |
| 3 | GPU | 43.62 s | 2.19 s | 19.91x | 12.07 s | 0.64 s | 18.84x | 11.67 ms |
| 4 | Stock | 51.80 s | 1.79 s | 28.86x | 7.72 s | 0.63 s | 12.35x | 6.36 ms |

### 2. BF Tweet — centred Blue + Pin author + 4 stops on 4x tall post (2 runs, 125 frames, motion frames 0..100)

| Run | Stock total | GPU total | Total speedup | Stock motion | GPU motion | Motion speedup | GPU hold median |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 75.66 s | 10.21 s | 7.41x | 49.15 s | 9.81 s | 5.01x | 14.43 ms |
| 2 | 63.85 s | 23.29 s | 2.74x | 52.26 s | 22.79 s | 2.29x | 12.39 ms |

*Memory caveat:* On 16 GB Apple silicon, running the 28-node 32-bit float Stock graph across 125 frames of a `2376x5864` 4x capture caused Resolve's Fusion RAM cache to balloon into swap (>18 GB swap), degrading Run 2 on the shared machine. The GPU Fuse allocates a single output image and reuses it zero-copy on holds.

### 3. BF Forecast — 9-to-3 bar chart (3 uncached runs, 125 frames, motion frames 50..70)

| Run | Stock total | GPU total | Total speedup | Stock motion | GPU motion | Motion speedup | GPU hold median |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 6.68 s | 1.16 s | 5.76x | 0.83 s | 0.40 s | 2.08x | 6.19 ms |
| 2 | 8.45 s | 0.74 s | 11.40x | 1.37 s | 0.22 s | 6.27x | 4.42 ms |
| 3 | 6.76 s | 1.13 s | 5.98x | 0.83 s | 0.39 s | 2.16x | 6.30 ms |

## Pixel parity

On stationary 1:1 frames exported as lossless UHD PNGs from Resolve and verified with `bloodshot-fusion verify-pixels`:

- **3x desktop (`1782 px`, 1,407,780 pixels):** Stock `0/255` max delta, GPU `0/255` max delta.
- **4x desktop (`2376 px`, 2,242,944 pixels):** Stock `0/255` max delta, GPU `0/255` max delta.
- **Pre-linearised DWG solid backdrop (`0x2240DC`):** rendered `[34, 64, 220]` (`0/255` delta) with zero `ColorSpaceTransform` node.

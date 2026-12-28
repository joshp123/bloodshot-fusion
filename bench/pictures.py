"""Compare every decoded 8-bit RGB channel in the two distributed Forecast exports."""
from pathlib import Path
import cv2

cv2.setNumThreads(1)
root = Path(__file__).resolve().parents[1] / "docs/media"
streams = [cv2.VideoCapture(str(root / f"forecast-{name}.mp4"),
                            cv2.CAP_FFMPEG, [cv2.CAP_PROP_N_THREADS, 1])
           for name in ("stock", "gpu")]
errors = []
try:
    for movie in streams:
        if movie.get(cv2.CAP_PROP_FPS) != 25:
            raise RuntimeError("Both examples must decode at 25p")
    for frame in range(322):
        pair = [s.read()[1] for s in streams]
        if any(image is None or image.shape != (2160, 3840, 3) for image in pair):
            raise RuntimeError(f"Missing UHD picture at {frame}")
        errors.append(sum(cv2.mean(cv2.absdiff(*pair))[:3]) / 3)
    if any(s.read()[0] for s in streams):
        raise RuntimeError("Expected 322 frames")
finally:
    for stream in streams:
        stream.release()
print(f"Mean absolute channel difference {sum(errors) / len(errors):.4f} / 255")
print(f"Largest frame mean {max(errors):.4f} at zero-based frame {errors.index(max(errors))}")

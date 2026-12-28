"""Verify every visible RGB pixel against the original PNG without resampling."""

import argparse
from pathlib import Path

from PIL import Image, ImageChops


def verify(capture, frame, rows, at):
    begin, end = rows
    left, top = at
    with Image.open(capture) as src, Image.open(frame) as dest:
        if src.format != "PNG" or dest.format != "PNG":
            raise ValueError("Use the original capture and a lossless PNG frame")
        if not 0 <= begin < end <= src.height:
            raise ValueError("Reading window is outside the capture")
        right, bottom = left + src.width, top + end - begin
        if left < 0 or top < 0 or right > dest.width or bottom > dest.height:
            raise ValueError("Reading window is outside the frame")
        expected = src.crop((0, begin, src.width, end)).convert("RGB")
        actual = dest.crop((left, top, right, bottom)).convert("RGB")
        diff = ImageChops.difference(expected, actual)
        r, g, b = diff.split()
        largest = ImageChops.lighter(r, ImageChops.lighter(g, b))
        total = src.width * (end - begin)
        return total, total - largest.histogram()[0], largest.getextrema()[1]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path)
    parser.add_argument("frame", type=Path)
    parser.add_argument("--rows", nargs=2, type=int, required=True, metavar=("START", "END"))
    parser.add_argument("--at", nargs=2, type=int, required=True, metavar=("X", "Y"))
    args = parser.parse_args()
    count, changed, maximum = verify(args.capture, args.frame, args.rows, args.at)
    print(f"{changed:,} of {count:,} pixels differ. Maximum RGB channel error {maximum}/255.")
    raise SystemExit(int(changed != 0))

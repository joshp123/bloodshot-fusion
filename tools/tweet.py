"""One-time placement of the native Tweet effect on an original Media Pool still."""

from dataclasses import dataclass
import json
from math import isclose
from pathlib import Path
import struct
import re
from typing import Optional, Tuple

from .revise import _bind, instance, revise


@dataclass(frozen=True)
class Reading:
    """The first window starts at row zero. The end row is exclusive."""
    first_end: int
    last_start: int
    last_end: Optional[int] = None

    def rows(self, height):
        end = self.last_end if self.last_end is not None else height
        limits = self.first_end, self.last_start, end
        if (any(type(n) is not int for n in limits) or not 0 < self.first_end <= height
                or not 0 <= self.last_start < end <= height):
            raise ValueError("Reading stop outside capture")
        return limits


@dataclass(frozen=True)
class Tweet:
    """Exclusive bottom rows of the parts present in a full-resolution capture.

    Rows between the last part and the bottom are the timestamp and engagement
    footer. Missing parts take no space. Reading stops use original pixel rows.
    """
    header: int
    body: int
    picture: Optional[int] = None
    quote: Optional[int] = None
    note: Optional[int] = None
    excerpt: Optional[Tuple[int, int]] = None
    omit_in_quote: Optional[Tuple[int, int]] = None
    reading: Optional[Reading] = None
    preview_top: Optional[int] = None

    @classmethod
    def from_capture(cls, data, *, reading=None, preview_top=None):
        """Use measured section and line ends from a browser capture."""
        lines = data.get("lines", [])
        if lines and (not all(type(n) is int for n in lines) or sorted(set(lines)) != lines
                      or lines[0] <= data["header"] or lines[-1] != data["body"]):
            raise ValueError("Check capture line ends against the body")
        if not reading and lines:
            target = data["width"] * 0.63
            first = min(lines, key=lambda n: abs(n - target))
            if data.get("picture", float("inf")) <= data["width"] * 0.9:
                first = data["picture"]
            if data.get("quote") or data.get("picture") or data.get("note"):
                last = data["picture"] if data.get("quote") and data.get("picture") else data["body"]
            elif data["body"] <= target:
                last = 0
            else:
                last = min(lines, key=lambda n: abs(n - data["body"] + target))
            reading = Reading(first, last)
        post = cls(header=data["header"], body=data["body"], picture=data.get("picture"),
                   quote=data.get("quote"), note=data.get("note"), reading=reading, preview_top=preview_top)
        post.layout(data["width"], data["height"])
        return post

    def layout(self, width, height):
        end = self.body
        result = dict(SourceWidth=width, SourceHeight=height, HeaderEnd=self.header, BodyEnd=end)
        if not (0 < width <= 100000 and 0 <= self.header <= self.body <= height <= 100000):
            raise ValueError("Check header, body and full resolution dimensions")
        for key, bottom in (("PictureEnd", self.picture), ("QuoteEnd", self.quote), ("NoteEnd", self.note)):
            if bottom is not None:
                if not end < bottom <= height:
                    raise ValueError(f"{key} must follow the previous part inside the capture")
                end = bottom
            result[key] = end
        a, b = self.excerpt if self.excerpt is not None else (self.header, self.body)
        if not self.header <= a <= b <= self.body or (a == b and self.header != self.body):
            raise ValueError("Excerpt must be inside the post body")
        cut = tail = result["QuoteEnd"]
        if self.omit_in_quote is not None:
            cut, tail = self.omit_in_quote
            if not self.quote or not result["PictureEnd"] < cut < tail <= self.quote:
                raise ValueError("Omission must be inside an attached quote")
        result.update(ExcerptTop=a, ExcerptEnd=b, QuoteCut=cut, QuoteTail=tail)
        if any(type(n) is not int for n in result.values()):
            raise ValueError("Use integer pixel rows from the unscaled original")
        return result


def dimensions(item):
    size = item.GetClipProperty("Resolution")
    match = re.fullmatch(r"(\d+)\s*[xX×]\s*(\d+)", str(size).strip())
    if not match:
        raise ValueError(f"Unknown source resolution: {size}")
    return tuple(map(int, match.groups()))


def _layout(item, tweet, quoted, *, legacy=False):
    data = tweet.layout(*dimensions(item))
    w = h = footer = 0
    if quoted:
        if not tweet.quote:
            raise ValueError("A linked original needs an embedded quote in the main capture")
        original, original_tweet = quoted
        if original.GetMediaId() == item.GetMediaId():
            raise ValueError("Use the quoted post's own capture")
        w, h = dimensions(original)
        footer = original_tweet.layout(w, h)["NoteEnd"]
    data.update(LinkedWidth=w, LinkedHeight=h, LinkedFooter=footer)
    if legacy:
        return data
    for key in ("ExcerptTop", "ExcerptEnd", "QuoteCut", "QuoteTail"):
        del data[key]
    if tweet.excerpt or tweet.omit_in_quote:
        raise ValueError("Use full captures and reading stops. Cropped excerpts require the legacy kit.")
    first, landing, bottom = _stops(tweet, data["SourceHeight"])
    preview = tweet.preview_top if tweet.preview_top is not None else data["PictureEnd"]
    if type(preview) is not int or not 0 <= preview <= data["PictureEnd"]:
        raise ValueError("Preview start must fall at or before the inline quote")
    qfirst, qlanding, qbottom = _stops(quoted[1], h) if quoted else (0, 0, 0)
    data.update(First=first, Landing=landing, Stop=bottom, Preview=preview,
                QuoteFirst=qfirst, QuoteLanding=qlanding, QuoteStop=qbottom)
    return data


def _stops(post, height):
    if post.reading is not None:
        return post.reading.rows(height)
    # No guessed line breaks. The measured end of the body and the next
    # whole section are the default stops.
    start = post.body if post.picture or post.quote or post.note else 0
    return post.body or height, start, height


_LEGACY = {
    "Show": ("Tweet with quote", "Tweet only", "Quote first", "Quote only"),
    "View": ("Fit", "Scroll", "Excerpt"),
    "Place": ("Centre", "Left", "Right"),
    "Background": ("Over camera", "Solid"),
}


_CHOICES = {
    "Show": ("Fit tweet with quote", "Tweet only", "Quote first, then tweet",
             "Scroll quoted original", "Fit quoted original", "Tweet first, then quote", "Scroll tweet",
             "Scroll to picture"),
    "Place": ("Centre", "Left", "Right"),
    "Background": ("Over camera", "Blue"),
}


def _editor_fields(fields, *, legacy=False):
    """Allow the same menu labels that Resolve presents to the editor."""
    values = dict(fields)
    for name, options in (_LEGACY if legacy else _CHOICES).items():
        value = values.get(name, 0)
        if isinstance(value, str):
            if value not in options:
                raise ValueError(f"{name} must be one of {options}")
            values[name] = options.index(value)
        elif value not in range(len(options)):
            raise ValueError(f"Unknown {name} option")
    return values


def attach_tweet(resolve, clip, tweet, *, quoted=None, effect=None, post_item=None, **fields):
    """Set up a fresh still once. quoted is an optional (MediaPoolItem, Tweet) pair."""
    effect = effect or ("BF Tweet" if "View" in fields else "BF Twitter")
    legacy = effect in ("BF Tweet", "BF Tweet GPU")
    fields = _editor_fields(fields, legacy=legacy)
    host = clip.GetMediaPoolItem() if clip else None
    item = post_item if post_item is not None else host
    if not item:
        raise ValueError("Select an original still from the Media Pool")
    data = _layout(item, tweet, quoted, legacy=legacy)
    if not host or (host.GetMediaId() != item.GetMediaId() and
                    (not quoted or host.GetMediaId() != quoted[0].GetMediaId())):
        raise ValueError("The clip must carry the post or the linked original")
    if fields.get("Show") in (2, 3, 4, 5) and not tweet.quote:
        raise ValueError("Select a capture containing a quote")
    if fields.get("Show") == 7 and (tweet.picture is None or not fields.get("Picture", True)):
        raise ValueError("Scroll to picture requires a visible picture")
    if not legacy and fields.get("Show") in (3, 4) and not quoted:
        raise ValueError("Link the original capture to show the full quoted post")
    if fields.get("View") == 2 and tweet.excerpt is None:
        raise ValueError("Choose an excerpt before using excerpt mode")

    def prepare(comp):
        primary = comp.FindTool("Original")
        if not (primary.SetInput("MediaID", item.GetMediaId()) and
                primary.GetInput("MediaID") == item.GetMediaId()):
            raise RuntimeError("Could not bind the primary post")
        source = comp.FindTool("Quoted")
        linked = quoted[0] if quoted else item
        if not (source and source.SetInput("MediaSource", "MediaPool") and
                source.SetInput("MediaID", linked.GetMediaId()) and
                source.GetInput("MediaID") == linked.GetMediaId()):
            raise RuntimeError("Could not link the quoted original")
        driver = comp.FindTool("Fields") or comp.FindTool("Canvas")
        for key, value in data.items():
            if not driver.SetInput("F" + key, value) or driver.GetInput("F" + key) != value:
                raise RuntimeError(f"Could not bind {key}")

    if not legacy:
        for key in ("Picture", "Note", "Pin", "Views"):
            if key in fields:
                if fields[key] not in (0, 1):
                    raise ValueError(f"{key} must be a checkbox value")
                fields[key] = int(fields[key])
    return _bind(resolve, clip, effect, fields, prepare)


def check_tweet(clip, tweet, *, quoted=None, post_item=None):
    """Confirm both source links and their layout without touching editor controls."""
    comp, group = instance(clip)
    item = post_item if post_item is not None else clip.GetMediaPoolItem()
    if comp.FindTool("Original").GetInput("MediaID") != item.GetMediaId():
        raise ValueError("Primary post changed")
    linked = quoted[0] if quoted else item
    if comp.FindTool("Quoted").GetInput("MediaID") != linked.GetMediaId():
        raise ValueError("Quoted original changed")
    driver = comp.FindTool("Fields") or comp.FindTool("Canvas")
    legacy = bool(getattr(driver, "FView", None))
    for key, value in _layout(item, tweet, quoted, legacy=legacy).items():
        if not isclose(driver.GetInput("F" + key), value):
            raise ValueError(f"Capture layout changed at {key}")
    return group


def attach_capture(resolve, clip, filename, *, post_item=None, quoted_item=None, reading=None,
                   quote_reading=None, preview_top=None, **fields):
    """Place a measured post.json on an existing still without rewriting the images."""
    path = Path(filename).resolve()
    data = json.loads(path.read_text())
    host = clip.GetMediaPoolItem()
    item = post_item if post_item is not None else host

    def check(info, media):
        file = Path(info["file"])
        if file.name != info["file"] or not file.name:
            raise ValueError("Expected the capture filename beside post.json")
        source = (path.parent / file).resolve()
        if not media or Path(media.GetClipProperty("File Path")).resolve() != source:
            raise ValueError("Media Pool item does not match the capture file")
        with source.open("rb") as fp:
            header = fp.read(24)
        if (header[:8] != b"\x89PNG\r\n\x1a\n" or len(header) != 24 or
                struct.unpack(">II", header[16:]) != (info["width"], info["height"]) or
                dimensions(media) != (info["width"], info["height"])):
            raise ValueError("Capture dimensions changed")

    check(data, item)
    post = Tweet.from_capture(data, reading=reading, preview_top=preview_top)
    linked = None
    if "quoted" in data:
        info = data["quoted"]
        if not data.get("quoteUrl") or data["quoteUrl"] != info.get("url"):
            raise ValueError("The quoted original does not match the inline link")
        original = quoted_item if quoted_item is not None else host
        check(info, original)
        linked = original, Tweet.from_capture(info, reading=quote_reading)
    elif quoted_item is not None:
        raise ValueError("No matching original in this capture")
    return attach_tweet(resolve, clip, post, quoted=linked, post_item=item, **fields)


_FLAGS = ("Picture", "Note", "Pin", "Views")
_LABELS = ("Show", "Hold", "Travel", *_FLAGS, "Place", "Background", "Size")


def inspect_tweet(clip):
    """Read the actual controls, bound originals and protected fields on a placed effect."""
    comp, group = instance(clip)
    driver = comp.FindTool("Fields") or comp.FindTool("Canvas")
    if not driver or not comp.FindTool("Quoted") or not getattr(driver, "FPreview", None):
        raise ValueError("Expected a current Twitter effect")
    sources = {}
    for key in ("Original", "Quoted"):
        node = comp.FindTool(key)
        media_id = node.GetInput("MediaID")
        if not media_id or node.GetData("MediaProps.MEDIA_ID") != media_id:
            raise ValueError(f"{key} did not resolve to the bound source")
        prefix = "Linked" if key == "Quoted" and driver.GetInput("FLinkedWidth") else "Source"
        for axis in ("Width", "Height"):
            if node.GetData("MediaProps.MEDIA_" + axis.upper()) != driver.GetInput("F" + prefix + axis):
                raise ValueError(f"{key} changed size. Check its capture and reading stops.")
        sources[key] = media_id
    controls, protected = {}, []
    for key in _LABELS:
        v = group.GetInput(key)
        if key in _CHOICES:
            v = _CHOICES[key][int(v)]
        elif key in _FLAGS:
            v = bool(v)
        controls[key] = v
        ports = (getattr(group, key), getattr(driver, "F" + key))
        if any(p.GetConnectedOutput() or p.GetKeyFrames() or p.GetExpression() for p in ports):
            protected.append(key)
    show = list(_CHOICES["Show"])
    if driver.GetInput("FQuoteEnd") == driver.GetInput("FPictureEnd"):
        show = [show[0], show[6], show[7]]
    if len(set(sources.values())) < 2:
        show = [label for label in show if "quoted original" not in label]
    if driver.GetInput("FPictureEnd") == driver.GetInput("FBodyEnd") or not controls["Picture"]:
        show.remove("Scroll to picture")
    return dict(clip=clip.GetUniqueId(), start=clip.GetStart(), end=clip.GetEnd(), choices=show,
                host=clip.GetMediaPoolItem().GetMediaId(), sources=sources,
                controls=controls, protected=protected)


def change_tweet(clip, key, value, *, expected):
    """Change one named control only if the editor's clip still matches the previous read."""
    before = inspect_tweet(clip)
    if before != expected:
        raise ValueError("The clip changed. Inspect it again before editing.")
    if key not in _LABELS or key in before["protected"]:
        raise ValueError(f"{key} is unavailable or animated")
    encoded = _editor_fields({key: value})[key]
    if key in _FLAGS:
        if type(value) is not bool:
            raise ValueError(f"Use a boolean for {key}")
        encoded = int(value)
    if key == "Show" and _CHOICES["Show"][int(encoded)] not in before["choices"]:
        raise ValueError("This capture does not support the requested view")
    revise(clip, key, encoded)
    return inspect_tweet(clip)

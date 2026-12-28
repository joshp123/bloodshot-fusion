"""One-time placement of the native Tweet effect on an original Media Pool still."""

from dataclasses import dataclass
from math import isclose
import re
from typing import Optional, Tuple

from .revise import _bind, instance


@dataclass(frozen=True)
class Tweet:
    """Exclusive bottom rows of the parts present in a full-resolution capture.

    Rows between the last part and the bottom are the timestamp and engagement
    footer. Missing parts take no space. Each excerpt uses original pixel rows.
    """
    header: int
    body: int
    picture: Optional[int] = None
    quote: Optional[int] = None
    note: Optional[int] = None
    excerpt: Optional[Tuple[int, int]] = None
    omit_in_quote: Optional[Tuple[int, int]] = None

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


def _layout(item, tweet, quoted):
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
    return data


_CHOICES = {
    "Show": ("Tweet with quote", "Tweet only", "Quote first", "Quote only"),
    "View": ("Fit", "Scroll", "Excerpt"),
    "Place": ("Centre", "Left", "Right"),
    "Background": ("Over camera", "Solid"),
}


def _editor_fields(fields):
    """Allow the same menu labels that Resolve presents to the editor."""
    values = dict(fields)
    for name, options in _CHOICES.items():
        value = values.get(name, 0)
        if isinstance(value, str):
            if value not in options:
                raise ValueError(f"{name} must be one of {options}")
            values[name] = options.index(value)
        elif value not in range(len(options)):
            raise ValueError(f"Unknown {name} option")
    return values


def attach_tweet(resolve, clip, tweet, *, quoted=None, effect="BF Tweet", **fields):
    """Set up a fresh still once. quoted is an optional (MediaPoolItem, Tweet) pair."""
    fields = _editor_fields(fields)
    item = clip.GetMediaPoolItem() if clip else None
    if not item:
        raise ValueError("Select an original still from the Media Pool")
    data = _layout(item, tweet, quoted)
    if fields.get("Show") in (2, 3) and not tweet.quote:
        raise ValueError("Select a capture containing a quote")
    if fields.get("View") == 2 and tweet.excerpt is None:
        raise ValueError("Choose an excerpt before using excerpt mode")

    def prepare(comp):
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

    return _bind(resolve, clip, effect, fields, prepare)


def check_tweet(clip, tweet, *, quoted=None):
    """Confirm both source links and their layout without touching editor controls."""
    comp, group = instance(clip)
    item = clip.GetMediaPoolItem()
    linked = quoted[0] if quoted else item
    if comp.FindTool("Quoted").GetInput("MediaID") != linked.GetMediaId():
        raise ValueError("Quoted original changed")
    driver = comp.FindTool("Fields") or comp.FindTool("Canvas")
    for key, value in _layout(item, tweet, quoted).items():
        if not isclose(driver.GetInput("F" + key), value):
            raise ValueError(f"Capture layout changed at {key}")
    return group

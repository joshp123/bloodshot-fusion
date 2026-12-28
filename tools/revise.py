"""Optional Resolve scripting helpers. Ordinary Inspector edits need none of these."""

import math
import re


def instance(clip):
    if not clip:
        raise ValueError("Select one timeline item")
    comps = [effect.GetFusionComp() for effect in (clip.GetEffects("fusion") or [])]
    comps += [clip.GetFusionCompByIndex(i + 1) for i in range(clip.GetFusionCompCount())]
    choices = [(c, g) for c in comps if c for g in c.GetToolList(False, "GroupOperator").values()
               if g.Name.startswith("BF")]
    if len(choices) != 1:
        raise ValueError("Expected one Bloodshot Fusion group on the clip")
    comp, group = choices[0]
    original = comp.FindTool("Original")
    if original:
        source_ids = {original.GetInput("MediaID")}
        quoted = comp.FindTool("Quoted")
        if quoted:
            source_ids.add(quoted.GetInput("MediaID"))
        media = clip.GetMediaPoolItem()
        if not media or not media.GetMediaId() or media.GetMediaId() not in source_ids:
            raise ValueError("Clip changed. Check the bound capture in Source.")
    return comp, group


def validate_passage(clip, fields):
    """Check the supplied passage against the actual resolution and current cut."""
    resolution = clip.GetMediaPoolItem().GetClipProperty("Resolution")
    match = re.fullmatch(r"(\d+)\s*[xX×]\s*(\d+)", str(resolution).strip())
    if not match:
        raise ValueError(f"Unknown source resolution: {resolution}")
    width, height = map(int, match.groups())
    rows = fields["Rows"]
    start, end = fields["From"], fields["To"]
    if not (0 < rows <= min(height, 32000) and 0 <= min(start, end)
            and max(start, end) + rows <= height and max(start, end) <= 32000):
        raise ValueError("Reading window falls outside the source")
    if not 0 <= fields["Left"] <= fields["Right"] <= min(width, 32000) or not 0 <= fields["Line"] < height:
        raise ValueError("Emphasis falls outside the source")
    if not 0 <= fields["Hold"] <= 60 or not 0.04 <= fields["Travel"] <= 30:
        raise ValueError("Hold or scroll duration outside the Inspector range")
    if start != end and 25 * (fields["Hold"] + fields["Travel"]) > clip.GetDuration() - 1 + 1e-5:
        raise ValueError("The clip would end before the last row lands")


def attach(resolve, clip, *, first, rows, last=None, hold=2, travel=1.4, underline=(0, 0, 0)):
    """Attach the shipped 25p Passage effect once. Coordinates are source pixels."""
    if not clip or not clip.GetMediaPoolItem() or clip.GetEffects("fusion"):
        raise ValueError("Expected a fresh Media Pool still without a Fusion effect")
    left, right, y = underline
    fields = dict(From=first, To=first if last is None else last, Rows=rows,
                  Hold=hold, Travel=travel, Line=y, Left=left, Right=right)
    validate_passage(clip, fields)
    return bind(resolve, clip, "BF Passage", **fields)


def bind(resolve, clip, name, **fields):
    """Bind the full-resolution original in any generated source effect."""
    return _bind(resolve, clip, name, fields)


def _bind(resolve, clip, name, fields, prepare=None):
    if not clip or not clip.GetMediaPoolItem() or clip.GetEffects("fusion"):
        raise ValueError("Expected a fresh Media Pool still without a Fusion effect")
    matches = [e for e in resolve.GetEffectsList("video")
               if e["category"] == "fusion" and e["name"] == name]
    if len(matches) != 1:
        raise RuntimeError(f"Install a single copy of {name} and restart Resolve")
    effect = clip.AddEffect("fusion", matches[0]["id"])
    if not effect:
        raise RuntimeError("Could not attach the effect")
    try:
        comp = effect.GetFusionComp()
        comp.Lock()
        try:
            src = comp.FindTool("Original")
            if not (src.SetInput("MediaSource", "MediaPool") and
                    src.SetInput("MediaID", clip.GetMediaPoolItem().GetMediaId())):
                raise RuntimeError("Could not bind the full size source")
            if prepare:
                prepare(comp)
            elif comp.FindTool("Quoted"):
                raise ValueError("Use attach_tweet with measured section boundaries")
            _, group = instance(clip)
            published = {p.ID for p in group.GetInputList().values()}
            for field, value in fields.items():
                if field not in published or not group.SetInput(field, value):
                    raise RuntimeError(f"Resolve rejected {field}")
                seen = group.GetInput(field)
                if seen != value and (isinstance(value, str) or not math.isclose(seen, value, abs_tol=1e-5)):
                    raise RuntimeError(f"Resolve limited {field} to {seen}")
        finally:
            comp.Unlock()
    except Exception:
        if not clip.DeleteEffects([effect]):
            raise RuntimeError("Could not roll back the new effect")
        raise
    return group


def revise(clip, field, value):
    """Use a stable ID from Scene.slider or Scene.words, never a translated label."""
    comp, group = instance(clip)
    owner = comp.FindTool("Fields") or comp.FindTool("Canvas")
    if not owner or not field.isascii() or not field.isalnum():
        raise ValueError("No matching title control")
    port = next((p for p in owner.GetInputList().values() if p.ID == "F" + field), None)
    if not port or field not in {p.ID for p in group.GetInputList().values()}:
        raise ValueError(f"{field} is not a published text or number control")
    if port.GetConnectedOutput() or port.GetExpression():
        raise ValueError(f"{field} already has animation, a connection or an expression")
    previous = group.GetInput(field)
    if isinstance(previous, str):
        multiline = field in ("PostBody", "QuoteBody")
        if not isinstance(value, str) or not value.strip() or not (
                value.replace("\n", " ") if multiline else value).isprintable():
            raise ValueError(f"Expected printable text for {field}")
        if owner.Name == "Canvas" and any(c not in "–—‘’“”•…€£°×" and not 32 <= ord(c) <= 126 for c in value):
            raise ValueError("Text contains a character outside the title font atlas")
    elif type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError("Expected a finite number")
    if group.Name == "BFPassage":
        values = {k: group.GetInput(k) for k in ("From", "To", "Rows", "Hold", "Travel", "Left", "Right", "Line")}
        values[field] = value
        validate_passage(clip, values)
    if not group.SetInput(field, value):
        raise RuntimeError(f"Could not change {field}")
    actual = group.GetInput(field)
    if actual == value or (isinstance(actual, (float, int)) and
                           math.isclose(actual, value, rel_tol=1e-6, abs_tol=1e-6)):
        return actual
    if not group.SetInput(field, previous) or group.GetInput(field) != previous:
        raise RuntimeError(f"Resolve rejected {field} and could not restore its previous value")
    raise ValueError(f"Resolve limited {field} to {actual}. Previous value restored.")

"""Generate the minimal zero-width Variation Selector font (U+FE00..U+FE0F).

Flutter 3.44.8's CanvasKit `getMissingCodePoints` inspects cmap format 4/12
per code unit rather than format 14 UVS sequences, and `FontFallbackManager`
passes all text code points (not only missing ones) when any single code point
reports glyph ID 0. Consequently, emoji sequences containing U+FE0F (such as
U+2764 U+FE0F) trigger unrelated fallback font requests even when the bundled
COLRv1 emoji font already covers the sequence via cmap format 14.

This generator produces a tiny, deterministic, project-owned TTF mapping only
the 16 invisible Unicode Variation Selectors (U+FE00..U+FE0F) to zero-width
empty glyphs. Placed last in the font fallback chain, it preserves HarfBuzz
UVS shaping in NotoColorEmoji while preventing false missing-codepoint triggers.
No visible glyphs, CJK, Hangul, symbols, or flags are included.
"""
from __future__ import annotations

import hashlib
from pathlib import Path
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen

OUT_PATH = Path(__file__).resolve().parents[1] / "assets" / "fonts" / "AtomicVariationSelectors.ttf"
CODEPOINTS = list(range(0xFE00, 0xFE10))


def build_font(output: Path) -> None:
    glyph_order = [".notdef"] + [f"uni{cp:04X}" for cp in CODEPOINTS]
    cmap = {cp: f"uni{cp:04X}" for cp in CODEPOINTS}

    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(glyph_order)
    fb.setupCharacterMap(cmap)

    empty_glyph = TTGlyphPen(None).glyph()
    glyf = {name: empty_glyph for name in glyph_order}
    metrics = {name: (0, 0) for name in glyph_order}

    fb.setupGlyf(glyf)
    fb.setupHorizontalMetrics(metrics)
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({
        "familyName": "AtomicVariationSelectors",
        "styleName": "Regular",
        "uniqueFontIdentifier": "AtomicNotes-AtomicVariationSelectors-1.0",
        "fullName": "AtomicVariationSelectors Regular",
        "version": "Version 1.0",
        "psName": "AtomicVariationSelectors-Regular",
        "description": "Zero-width empty glyphs for Unicode Variation Selectors U+FE00..U+FE0F only.",
        "licenseDescription": "Repository-authored empty variation-selector table; CC0-1.0.",
    })
    fb.setupOS2(
        sTypoAscender=800,
        sTypoDescender=-200,
        usWinAscent=800,
        usWinDescent=200,
        usWeightClass=400,
    )
    fb.setupPost()
    # Deterministic timestamps in head table for reproducible builds.
    fb.font["head"].created = 3850000000
    fb.font["head"].modified = 3850000000
    output.parent.mkdir(parents=True, exist_ok=True)
    fb.save(str(output))


def main() -> None:
    build_font(OUT_PATH)
    data = OUT_PATH.read_bytes()
    print(f"Wrote {OUT_PATH} ({len(data)} bytes, sha256={hashlib.sha256(data).hexdigest()})")


if __name__ == "__main__":
    main()

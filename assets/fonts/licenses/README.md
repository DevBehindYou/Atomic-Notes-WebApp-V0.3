# Bundled Local Fonts & Licenses

All fonts in `assets/fonts/` are bundled locally so standard release builds
(`flutter build web --release --no-pub`) load both CanvasKit and fonts from the
app's own origin without contacting `gstatic.com`.

| Family | Files | Bytes | Source / Release | License |
| --- | --- | ---: | --- | --- |
| `Roboto` | `Roboto-Regular.ttf`, `Roboto-Medium.ttf`, `Roboto-Bold.ttf`, `Roboto-Italic.ttf`, `Roboto-BoldItalic.ttf` | 863,384 | Flutter `3.44.8` `material_fonts` cache | [Apache-2.0-Roboto.txt](Apache-2.0-Roboto.txt) |
| `BebasNeue` | `BebasNeue-Regular.ttf` | 56,136 | `Atomic-Notes-App-V0.3/assets/fonts/` | [OFL-BebasNeue.txt](OFL-BebasNeue.txt) (embedded TTF `name` table states `Copyright 2019 The Bebas Neue Project Authors`; copied OFL 1.1 text carries `Copyright © 2010 by Dharma Type`; both reference `http://scripts.sil.org/OFL`) |
| `HankenGrotesk` | `HankenGrotesk-Regular.ttf`, `HankenGrotesk-Medium.ttf`, `HankenGrotesk-Bold.ttf` | 171,632 | `Atomic-Notes-App-V0.3/assets/fonts/` | [OFL-HankenGrotesk.txt](OFL-HankenGrotesk.txt) |
| `JetBrainsMono` | `JetBrainsMono-Regular.ttf`, `JetBrainsMono-Medium.ttf` | 224,376 | `Atomic-Notes-App-V0.3/assets/fonts/` | [OFL-JetBrainsMono.txt](OFL-JetBrainsMono.txt) |
| `NotoSansDevanagari` | `NotoSansDevanagari.ttf` (variable `wght` 100–900, `wdth` 62.5–100; full `GDEF`/`GPOS`/`GSUB` shaping tables preserved, `551` cmap codepoints) | 641,944 | `google/fonts` `ofl/notosansdevanagari/NotoSansDevanagari[wdth,wght].ttf` @ `2bc5d431b584d89e646214bf6cfa75494e76ceea` (`sha256: 14ec4af41f27482216d1c2229f417ff9b1425e1babb014e57d1d40d03229853e`) | [OFL-NotoSansDevanagari.txt](OFL-NotoSansDevanagari.txt) |
| `NotoColorEmoji` | `NotoColorEmoji-COLRv1-noflags.ttf` (`COLR` v1 + `CPAL` + `GSUB`, `1,472` cmap codepoints, non-flag Unicode 18.0 emoji sequences intact) | 3,038,756 | `googlefonts/noto-emoji` release `v2026-09-24-unicode18_0` (`2D - v2.057`, commit `e20cbc2bbec1926686be9f9bee7d1d2cfa1fea0e`, `2D/fonts/Noto-COLRv1-noflags.ttf`, `sha256: 741815c198323b067670a1cfe6660ad8463ffcb8733314af30868eab9c4eb18b`) | [OFL-NotoColorEmoji.txt](OFL-NotoColorEmoji.txt) |
| `AtomicVariationSelectors` | `AtomicVariationSelectors.ttf` (zero-width empty glyphs for `U+FE00..U+FE0F` only; `17` glyphs incl. `.notdef`, zero visible glyphs) | 1,760 | Repository-generated via `tool/generate_variation_selectors_font.py` (`sha256: 7a8fe4d575344a8115be48bae8343ee39ff845fddc946cb347bbb875f79299b6`) | CC0-1.0 (project-authored empty variation-selector table) |
| `MaterialIcons` | Tree-shaken by Flutter build (`uses-material-design: true`) | 9,996 (built) | Flutter `3.44.8` `material_fonts` cache | [CC-BY-4.0-MaterialIcons.txt](CC-BY-4.0-MaterialIcons.txt) |

## Coverage & Fallback Notes

- **Covered locally (zero external requests, zero failed font requests):** ASCII/Latin, bold/italic/bold-italic (`Roboto` fallback), `·`, `×`, `–`, `—`, `‘`, `’`, `“`, `”`, `•`, `…`, `§`, `±`, Indian Rupee `₹`, right arrow `→`, Devanagari / Hindi (`NotoSansDevanagari`, full shaping), non-flag Unicode 18.0 color emoji (`NotoColorEmoji` COLRv1, placed ahead of `JetBrainsMono` in body/display chains so `⚡` `U+26A1` renders in color), and UI `MaterialIcons`.
- **Why `AtomicVariationSelectors.ttf` is bundled last:** Flutter `3.44.8`'s CanvasKit `getMissingCodePoints` inspects `cmap` format 4/12 per code unit rather than format 14 UVS tables (`NotoColorEmoji` covers `U+2764 + U+FE0F` via format 14 UVS), and `FontFallbackManager.ensureFontsSupportText` passes all text code points (not just missing ones) to `addMissingCodePoints`. Placing empty zero-width glyphs for `U+FE00..U+FE0F` last preserves HarfBuzz UVS color emoji shaping while preventing false missing-font fetches for `U+FE0F` sequences. No visible glyphs are covered, so genuinely missing scripts (CJK, Hangul, flags) still fail visibly on their first fallback attempt.
- **Outside bundled scope:** Regional flag emoji (omitted by choosing the `-noflags` COLRv1 build to save ~2 MB), and other scripts not bundled yet (e.g., CJK, Arabic, Tamil). Text for unsupported glyphs is preserved faithfully.
- **Bootstrap:** `web/flutter_bootstrap.js` resolves both `canvasKitBaseUrl` (`canvaskit/`) and `fontFallbackBaseUrl` (`assets/fonts/fallback/`) against `document.baseURI`, and wraps `window.fetch` strictly for `fontFallbackBaseUrl` (resolving relative URLs against `document.baseURI`) with a 5-minute cooldown after a failed HTTP response/error so the first missing-resource failure stays visible while preventing Flutter 3.44.8's per-frame retry storm.

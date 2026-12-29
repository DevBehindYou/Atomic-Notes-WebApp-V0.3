# Bundled Local Fonts & Licenses

All fonts in `assets/fonts/` are bundled locally so the WebApp never depends on
`https://fonts.gstatic.com/` for startup typography, Material icons, or UI
punctuation/symbols.

| Family | Files | Bytes | Source | License |
| --- | --- | ---: | --- | --- |
| `Roboto` | `Roboto-Regular.ttf`, `Roboto-Medium.ttf`, `Roboto-Bold.ttf`, `Roboto-Italic.ttf`, `Roboto-BoldItalic.ttf` | 863,384 | Flutter `3.44.8` `material_fonts` cache | [Apache-2.0-Roboto.txt](Apache-2.0-Roboto.txt) |
| `BebasNeue` | `BebasNeue-Regular.ttf` | 56,136 | `Atomic-Notes-App-V0.3/assets/fonts/` | [OFL-BebasNeue.txt](OFL-BebasNeue.txt) (embedded TTF `name` table states `Copyright 2019 The Bebas Neue Project Authors`; copied OFL 1.1 text carries `Copyright © 2010 by Dharma Type`; both reference `http://scripts.sil.org/OFL`) |
| `HankenGrotesk` | `HankenGrotesk-Regular.ttf`, `HankenGrotesk-Medium.ttf`, `HankenGrotesk-Bold.ttf` | 171,632 | `Atomic-Notes-App-V0.3/assets/fonts/` | [OFL-HankenGrotesk.txt](OFL-HankenGrotesk.txt) |
| `JetBrainsMono` | `JetBrainsMono-Regular.ttf`, `JetBrainsMono-Medium.ttf` | 224,376 | `Atomic-Notes-App-V0.3/assets/fonts/` | [OFL-JetBrainsMono.txt](OFL-JetBrainsMono.txt) |
| `MaterialIcons` | Tree-shaken by Flutter build (`uses-material-design: true`) | 9,996 (built) | Flutter `3.44.8` `material_fonts` cache | [CC-BY-4.0-MaterialIcons.txt](CC-BY-4.0-MaterialIcons.txt) |

## Glyph Coverage Notes

- **Covered locally:** ASCII/Latin, bold/italic/bold-italic (`Roboto` fallback), `·`, `×`, `–`, `—`, `‘`, `’`, `“`, `”`, `•`, `…`, `§`, `±`, Indian Rupee `₹` (`Roboto`/`BebasNeue`), right arrow `→` (`HankenGrotesk`/`JetBrainsMono`), and UI `MaterialIcons`.
- **Not yet bundled locally (no redistributable assets on disk; not fetched externally and Windows system fonts are not copied):**
  - Devanagari / Hindi (e.g., `NotoSansDevanagari`, SIL OFL 1.1, ~150–400 KB `.ttf`/`.woff2` subset)
  - Color Emoji (e.g., `NotoColorEmoji`, SIL OFL 1.1 / Apache 2.0, ~1–2 MB subset or ~10–12 MB full `.woff2`)
- `web/flutter_bootstrap.js` sets `fontFallbackBaseUrl` to same-origin `assets/fonts/fallback/` so Flutter never emits third-party requests to `https://fonts.gstatic.com/s/`.

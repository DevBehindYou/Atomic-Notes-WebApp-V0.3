{{flutter_js}}
{{flutter_build_config}}

// Keep fallback font requests on the same origin instead of Flutter's default
// https://fonts.gstatic.com/s/ CDN. Bundled Roboto + Technical Editorial fonts
// satisfy UI, Latin, punctuation, rupee and arrow glyphs locally.
_flutter.loader.load({
  config: {
    fontFallbackBaseUrl: new URL("assets/fonts/fallback/", document.baseURI).href,
  },
});

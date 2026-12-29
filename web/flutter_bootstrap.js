{{flutter_js}}
{{flutter_build_config}}

(function () {
  const canvasKitBaseUrl = new URL("canvaskit/", document.baseURI).href;
  const fontFallbackBaseUrl = new URL("assets/fonts/fallback/", document.baseURI).href;

  // Flutter 3.44.8 removes failed fallback URLs from pendingFonts and retries on
  // subsequent text-layout/cursor-blink frames. Let the first attempt hit the
  // network so HTTP 404/failure stays visible to diagnostics and DevTools, then
  // suppress repeat requests for that same missing fallback URL for 5 minutes.
  const FALLBACK_RETRY_COOLDOWN_MS = 5 * 60 * 1000;
  const failedFallbackUntil = new Map();
  const nativeFetch = window.fetch.bind(window);
  window.fetch = function atomicScopedFallbackFetch(input, init) {
    let rawUrl = "";
    try {
      const candidate = typeof input === "string"
        ? input
        : (input && typeof input.url === "string" ? input.url : String(input));
      rawUrl = new URL(candidate, document.baseURI).href;
    } catch (_) {
      return nativeFetch(input, init);
    }
    if (!rawUrl.startsWith(fontFallbackBaseUrl)) {
      return nativeFetch(input, init);
    }
    const retryAfter = failedFallbackUntil.get(rawUrl);
    if (retryAfter !== undefined && Date.now() < retryAfter) {
      return Promise.reject(new TypeError("fallback_font_unavailable_cooldown"));
    }
    return nativeFetch(input, init).then(
      function (response) {
        if (!response.ok) {
          failedFallbackUntil.set(rawUrl, Date.now() + FALLBACK_RETRY_COOLDOWN_MS);
        } else {
          failedFallbackUntil.delete(rawUrl);
        }
        return response;
      },
      function (err) {
        failedFallbackUntil.set(rawUrl, Date.now() + FALLBACK_RETRY_COOLDOWN_MS);
        throw err;
      },
    );
  };

  _flutter.loader.load({
    config: {
      canvasKitBaseUrl,
      fontFallbackBaseUrl,
    },
  });
})();

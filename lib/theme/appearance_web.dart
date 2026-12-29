import 'dart:js_interop';

// An optional device preference only. Never store session or profile data here.
@JS('localStorage.getItem')
external JSString? _get(JSString key);
@JS('localStorage.setItem')
external void _set(JSString key, JSString value);
const _key = 'atomic.web.appearance.v1';

String? readMode() {
  try {
    return _get(_key.toJS)?.toDart;
  } catch (_) {
    return null;
  }
}

bool saveMode(String value) {
  try {
    _set(_key.toJS, value.toJS);
    return true;
  } catch (_) {
    return false;
  }
}

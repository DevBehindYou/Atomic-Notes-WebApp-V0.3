import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'vault_lifecycle.dart';
import 'vault_lifecycle_hooks.dart';

extension type _EventTarget(JSObject _) implements JSObject {
  external void addEventListener(JSString type, JSFunction listener);
  external void removeEventListener(JSString type, JSFunction listener);
}

extension type _Document(JSObject _) implements _EventTarget {
  external JSString get visibilityState;
}

@JS('document')
external _Document? get _document;

@JS('window')
external _EventTarget? get _window;

final class _WebVaultLifecycleHooks implements VaultLifecycleHooks {
  _WebVaultLifecycleHooks(this._controller) {
    final doc = _document;
    if (doc != null) {
      _visibilityListener = ((JSAny? _) {
        if (_detached) return;
        try {
          if (doc.visibilityState.toDart == 'hidden') {
            _controller.onVisibilityHidden();
          }
        } catch (_) {
          _controller.onVisibilityHidden();
        }
      }).toJS;
      doc.addEventListener('visibilitychange'.toJS, _visibilityListener!);
    }

    final win = _window;
    if (win != null) {
      _pageHideListener = ((JSAny? _) {
        if (_detached) return;
        _controller.onPageHide();
      }).toJS;
      _pageShowListener = ((JSAny? event) {
        if (_detached) return;
        var persisted = false;
        if (event != null && event.isA<JSObject>()) {
          final obj = event as JSObject;
          if (obj.has('persisted')) {
            final value = obj.getProperty('persisted'.toJS);
            if (value != null && value.isA<JSBoolean>()) {
              persisted = (value as JSBoolean).toDart;
            }
          }
        }
        _controller.onPageShow(persisted: persisted);
      }).toJS;
      win.addEventListener('pagehide'.toJS, _pageHideListener!);
      win.addEventListener('pageshow'.toJS, _pageShowListener!);
    }
  }

  final BrowserVaultController _controller;
  JSFunction? _visibilityListener;
  JSFunction? _pageHideListener;
  JSFunction? _pageShowListener;
  bool _detached = false;

  @override
  void detach() {
    if (_detached) return;
    _detached = true;
    final vis = _visibilityListener;
    _visibilityListener = null;
    if (vis != null) {
      try {
        _document?.removeEventListener('visibilitychange'.toJS, vis);
      } catch (_) {}
    }
    final hide = _pageHideListener;
    _pageHideListener = null;
    final show = _pageShowListener;
    _pageShowListener = null;
    if (hide != null || show != null) {
      try {
        final win = _window;
        if (win != null) {
          if (hide != null) {
            win.removeEventListener('pagehide'.toJS, hide);
          }
          if (show != null) {
            win.removeEventListener('pageshow'.toJS, show);
          }
        }
      } catch (_) {}
    }
  }
}

VaultLifecycleHooks attachVaultLifecycleHooks(
  BrowserVaultController controller,
) =>
    _WebVaultLifecycleHooks(controller);

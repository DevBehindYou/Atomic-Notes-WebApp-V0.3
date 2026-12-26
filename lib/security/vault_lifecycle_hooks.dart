import 'vault_lifecycle.dart';
import 'vault_lifecycle_hooks_stub.dart'
    if (dart.library.js_interop) 'vault_lifecycle_hooks_web.dart' as impl;

/// Detachable handle for browser vault lock lifecycle listeners.
abstract interface class VaultLifecycleHooks {
  /// Idempotently removes all registered listeners.
  void detach();
}

/// Attaches browser `visibilitychange`, `pagehide`, and `pageshow` listeners
/// that immediately lock [controller] and terminate its worker.
VaultLifecycleHooks attachVaultLifecycleHooks(
  BrowserVaultController controller,
) =>
    impl.attachVaultLifecycleHooks(controller);

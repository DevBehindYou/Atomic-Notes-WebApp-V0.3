import 'vault_lifecycle.dart';
import 'vault_lifecycle_hooks.dart';

final class _StubVaultLifecycleHooks implements VaultLifecycleHooks {
  @override
  void detach() {}
}

VaultLifecycleHooks attachVaultLifecycleHooks(
  BrowserVaultController controller,
) =>
    _StubVaultLifecycleHooks();

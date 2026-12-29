import 'dart:async';

import 'package:flutter/material.dart';

import '../api/browser_sync.dart';
import '../api/gateway_client.dart';
import 'local_notes_store.dart';
import 'local_notes_store_web.dart';
import 'local_workspace_view.dart';
import '../database/profile_store.dart';
import '../theme/appearance.dart';
import '../theme/atomic_icons.dart';
import '../theme/app_tokens.dart';
import '../theme/editorial.dart';
import 'browser_record_boundary.dart';
import 'browser_rewards_view.dart';
import 'sync_feedback.dart';
import 'upload_cooldown.dart';

// Guard only the push boundary. BrowserSync still owns pull, settlement,
// conflict recovery and replay ordering for every user-initiated action.
final class _SyncGateway implements GatewayClient {
  _SyncGateway(this.client, this.cooldown);

  final GatewayClient client;
  final UploadCooldown cooldown;

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) =>
      cooldown.send(owner, immutableEnvelope,
          () => client.push(owner, immutableEnvelope));

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) =>
      client.pull(owner, after);

  @override
  Future<String?> owner() => client.owner();

  @override
  Future<void> beginLogin() => client.beginLogin();

  @override
  Future<void> logout(String owner) => client.logout(owner);
}

Widget browserWorkspace({GatewayClient? gateway}) => AtomicWebApp(
      title: 'Atomic Notes',
      home: _Workspace(gateway ?? GatewayClient()),
    );

class _Workspace extends StatefulWidget {
  const _Workspace(this.gateway);
  final GatewayClient gateway;

  @override
  State<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<_Workspace> with WidgetsBindingObserver {
  GatewayClient get _gateway => widget.gateway;
  ProfileStore? _store;
  BrowserTabLease? _lease;
  ProfileSnapshot? _profile;
  UploadCooldown? _cooldown;
  Timer? _noticeExpiry;
  String? _owner;
  String? _status;
  int? _availableSlots;
  bool _busy = false;
  bool _conflict = false;
  bool _showRewards = false;
  var _workspace = GlobalKey<WorkspaceScreenState>();
  bool _checking = false;
  bool _suspended = false;
  bool _recheckRequested = false;
  ProfileSnapshot? _projected;
  late LocalNotesSnapshot _snapshot;
  late Set<String> _pending;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _run(_checkSession, checkingSession: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (_busy) {
      _recheckRequested = true;
    } else {
      _run(_checkSession, checkingSession: true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _closeProfile();
    super.dispose();
  }

  void _closeProfile() {
    _showRewards = false;
    _noticeExpiry?.cancel();
    _cooldown = null;
    _lease?.dispose();
    _lease = null;
    _store?.close();
    _store = null;
    _profile = null;
    _owner = null;
    _availableSlots = null;
    _conflict = false;
    _workspace = GlobalKey<WorkspaceScreenState>();
    _status = null;
    _projected = null;
    _snapshot = LocalNotesSnapshot([]);
    _pending = {};
    _suspended = false;
  }

  Future<void> _checkSession() async {
    // Discard transient rewards and pending UI callbacks on session recheck.
    _showRewards = false;
    _checking = true;
    _suspended = _store != null;
    String? owner;
    try {
      owner = await _gateway.owner();
      if (!mounted) return;
      if (owner == _owner && _store != null) {
        final fresh = await _store!.read();
        if (!mounted) return;
        _profile = fresh;
        _suspended = false;
        return;
      }
      if (_workspace.currentState?.editing == true) return;
    } finally {
      _checking = false;
    }
    _closeProfile();
    if (owner == null) return;
    final opened =
        await ProfileStore.open(BrowserOwnerContext(owner: owner, epoch: 1));
    if (!mounted) {
      opened.close();
      return;
    }
    _store = opened;
    _lease = BrowserTabLease(opened);
    _profile = await opened.read();
    _owner = owner;
    _cooldown = UploadCooldown(owner);
  }

  Future<void> _run(Future<void> Function() action,
      {bool checkingSession = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      // A tab that resumed mid-push still needs its completion or recovery
      // notice after the queued session check. Clear only on a new action.
      if (!checkingSession) {
        _status = null;
        _availableSlots = null;
      }
    });
    try {
      await action();
    } on GatewayFailure catch (error) {
      if (error.invalidSession) {
        if (_workspace.currentState?.editing == true) {
          _suspended = true;
        } else {
          _closeProfile();
        }
        _status = 'Your session changed. Sign in to access your saved notes.';
      } else {
        _status =
            'The server could not complete the request. Local edits are kept.';
      }
    } on BrowserRecordException {
      _status =
          'The browser could not complete the storage operation. Recheck your saved notes before retrying.';
    } catch (_) {
      _status =
          'The request could not be completed. Check your connection and try again.';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_recheckRequested) {
          _recheckRequested = false;
          unawaited(_run(_checkSession, checkingSession: true));
        }
      }
    }
  }

  Future<void> _sync({bool keepBoth = false, int? availableSlots}) async {
    final store = _store!;
    final lease = _lease!;
    final cooldown = _cooldown!;
    final SyncResult outcome;
    try {
      outcome = await BrowserSync(_SyncGateway(_gateway, cooldown), store,
              lease: lease)
          .run(keepBoth: keepBoth, availableSlots: availableSlots);
    } on SyncOwnershipLost {
      if (!mounted || !identical(store, _store)) return;
      final current = await store.read();
      if (!mounted || !identical(store, _store)) return;
      _profile = current;
      _status =
          'Another tab is syncing your notes. Your edits are saved in this browser — wait a moment and try Sync again.';
      return;
    } on UploadPaused {
      if (!mounted || !identical(store, _store)) return;
      _refreshNoticeAtExpiry(cooldown);
      final current = await store.read();
      if (!mounted || !identical(store, _store)) return;
      _profile = current;
      _conflict = false;
      return;
    } on GatewayFailure catch (error) {
      if (error.invalidSession) rethrow;
      // A pull may already have changed or protected notes before a refusal.
      final current = await store.read();
      if (!mounted || !identical(store, _store)) return;
      _profile = current;
      _conflict = false;
      _status = syncFailureMessage(error);
      if (error.noRowsCommitted && current.push == null) {
        final slots = error.availableSlots;
        if (slots != null &&
            current.notes.values.any((note) =>
                note.dirty &&
                !note.locked &&
                (note.serverVersion > 0 || slots > 0))) {
          _availableSlots = slots;
        }
      }
      return;
    }
    if (!mounted || !identical(_store, store)) return;
    _profile = await store.read();
    _conflict = outcome == SyncResult.conflict;
    _status = switch (outcome) {
      SyncResult.current => 'Notes are up to date.',
      SyncResult.morePending =>
        'Some changes are still saved in this browser. Select Sync again to continue.',
      SyncResult.conflict =>
        'A note changed on another device. Keep both versions to save your local edit as a separate note.',
      SyncResult.rejected =>
        'The server declined some notes. Local edits are still saved.',
      SyncResult.atLimit =>
        'Changes outside this batch are still saved in this browser. Sync again when space is available.',
      SyncResult.lockedPending =>
        'Some pending changes belong to locked notes. Unlock them in the mobile app and sync again.',
    };
  }

  // Timers can fire early. Recheck the deadline without dispatching any work.
  void _refreshNoticeAtExpiry(UploadCooldown cooldown) {
    _noticeExpiry?.cancel();
    final deadline = cooldown.retryAt;
    if (deadline == null) return;
    _noticeExpiry = Timer(deadline.difference(DateTime.now()), () {
      if (!mounted || !identical(cooldown, _cooldown)) return;
      if (cooldown.retryAt == null) {
        setState(() {});
      } else {
        _refreshNoticeAtExpiry(cooldown);
      }
    });
  }

  Widget _entry() {
    return Scaffold(
      body: SafeArea(
          child: Center(
              child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: AppearanceButton()),
                const SizedBox(height: 16),
                EditorialModule(
                    padding: const EdgeInsets.all(28),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const MascotStage(size: 96),
                          const SizedBox(height: 24),
                          const EditorialWorkspaceTitle(
                              section: 'Web workspace', title: 'Atomic Notes'),
                          const SizedBox(height: 12),
                          const Text('Sign in to open your synced notes.',
                              style: AppType.bodyMd),
                          const SizedBox(height: 24),
                          SizedBox(
                              width: double.infinity,
                              child: FilledButton(
                                  onPressed: _busy
                                      ? null
                                      : () => _run(_gateway.beginLogin),
                                  child: const Text('Sign in with Google'))),
                        ])),
                const SizedBox(height: 16),
                _buildWorkspaceStatus(false),
              ],
            )),
      ))),
    );
  }

  List<Widget> _actions(bool editing) {
    final disabled = _busy || editing;
    return [
      TextButton(
          onPressed: disabled ? null : () => _run(_sync),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (MediaQuery.sizeOf(context).width > 480) ...[
              Icon(
                  _pending.isEmpty
                      ? AtomicIcons.cloudCheck
                      : AtomicIcons.cloudUpload,
                  size: 20),
              const SizedBox(width: 6)
            ],
            const Text('Sync')
          ])),
      MenuAnchor(
        builder: (context, controller, _) => IconButton(
            tooltip: 'Account menu',
            onPressed: _busy
                ? null
                : () =>
                    controller.isOpen ? controller.close() : controller.open(),
            icon: const Icon(AtomicIcons.userCircle)),
        menuChildren: [
          MenuItemButton(
              leadingIcon: const Icon(AtomicIcons.coin),
              onPressed:
                  disabled ? null : () => setState(() => _showRewards = true),
              child: const Text('Rewards')),
          MenuItemButton(
              leadingIcon: const Icon(AtomicIcons.palette),
              onPressed: () => showAppearance(context),
              child: const Text('Appearance')),
          MenuItemButton(
              leadingIcon: const Icon(AtomicIcons.logout),
              onPressed: disabled
                  ? null
                  : () => _run(() async {
                        await _gateway.logout(_owner!);
                        _closeProfile();
                      }),
              child: const Text('Sign out')),
        ],
      )
    ];
  }

  @override
  Widget build(BuildContext context) {
    final profile = _profile;
    final store = _store;
    if (profile == null || store == null || _owner == null) return _entry();
    if (_showRewards) {
      return BrowserRewardsView(
          key: ObjectKey(store),
          gateway: _gateway,
          owner: _owner!,
          onBack: () => setState(() => _showRewards = false),
          onSessionChanged: () => setState(() {
                _closeProfile();
                _status =
                    'Your session changed. Sign in to access your saved notes.';
              }));
    }
    if (!identical(profile, _projected)) {
      _projected = profile;
      _snapshot = LocalProfileNotesStore.project(profile);
      _pending = {
        for (final note in profile.notes.values)
          if (note.dirty && !note.deleted && !note.locked) note.id
      };
    }
    final hidden = _checking || _suspended;
    final upToDate = _status == 'Notes are up to date.' &&
        !_busy &&
        _cooldown?.retryAt == null &&
        _availableSlots == null &&
        !_conflict;
    final workspace = LocalWorkspaceScreen(
      key: _workspace,
      storeFactory: () async => LocalProfileNotesStore.forAccount(store,
          canWrite: () =>
              mounted &&
              identical(store, _store) &&
              !_checking &&
              !_suspended &&
              !_busy,
          validate: validateBrowserSyncContent,
          onSaved: (after) {
            if (!mounted || !identical(store, _store)) return;
            setState(() {
              _profile = after;
              _availableSlots = null;
              _status = 'Saved in this browser. Sync to send the change.';
            });
          }),
      account: WorkspaceAccount(
          actions: _actions,
          syncSummary: upToDate ? _status : null,
          notice:
              upToDate ? const SizedBox.shrink() : _buildWorkspaceStatus(true),
          snapshot: _snapshot,
          pending: _pending,
          busy: _busy),
    );
    // Keep the old draft alive but remove its entire navigator, including image
    // overlays, from display, focus and semantics until the owner is verified.
    return Stack(fit: StackFit.expand, children: [
      Offstage(
          offstage: hidden,
          child: TickerMode(
              enabled: !hidden,
              child: ExcludeFocus(
                  excluding: hidden || _busy,
                  child: IgnorePointer(
                      ignoring: _busy,
                      child: Navigator(
                          key: ObjectKey(store),
                          pages: [MaterialPage<void>(child: workspace)],
                          onDidRemovePage: (_) {}))))),
      if (hidden)
        Scaffold(
            body: Center(
                child: SingleChildScrollView(
                    padding: const EdgeInsets.all(24),
                    child: EditorialModule(
                        child:
                            Column(mainAxisSize: MainAxisSize.min, children: [
                      const Text('Verify your account to resume',
                          style: AppType.headlineSm),
                      if (_checking)
                        const LinearProgressIndicator()
                      else ...[
                        const Text(
                            'Sign in to the original account and check your session.'),
                        FilledButton(
                            onPressed: _busy
                                ? null
                                : () =>
                                    _run(_checkSession, checkingSession: true),
                            child: const Text('Check session')),
                        TextButton(
                            onPressed:
                                _busy ? null : () => setState(_closeProfile),
                            child: const Text('Discard draft and close')),
                      ]
                    ]))))),
    ]);
  }

  Widget _buildWorkspaceStatus(bool signedIn) {
    final retryAt = _cooldown?.retryAt;
    final slots = _availableSlots;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (retryAt != null ||
            _status != null ||
            slots != null ||
            (signedIn && _conflict))
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpace.md),
            child: EditorialModule(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (retryAt != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(uploadCooldownMessage(retryAt)),
                    ),
                  if (_status case final message?)
                    Semantics(
                        liveRegion: true,
                        child: Row(children: [
                          Icon(
                              message == 'Notes are up to date.'
                                  ? AtomicIcons.cloudCheck
                                  : AtomicIcons.infoCircle,
                              size: 21,
                              color: context.colors.accentText),
                          const SizedBox(width: 10),
                          Expanded(child: Text(message, style: AppType.bodySm))
                        ])),
                  if (slots != null || (signedIn && _conflict))
                    Wrap(
                      spacing: AppSpace.sm,
                      children: [
                        if (slots != null)
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => _run(
                                      () => _sync(availableSlots: slots),
                                    ),
                            child: Text(slots == 0
                                ? 'Sync existing notes only'
                                : 'Sync what fits'),
                          ),
                        if (signedIn && _conflict)
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => _run(() => _sync(keepBoth: true)),
                            child: const Text('Keep both versions'),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

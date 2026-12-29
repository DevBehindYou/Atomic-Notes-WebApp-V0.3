import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../api/browser_sync.dart';
import '../api/gateway_client.dart';
import '../database/note.dart' show NoteKind, newId;
import '../database/profile_store.dart';
import '../theme/app_theme.dart';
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

Widget browserWorkspace({GatewayClient? gateway}) => MaterialApp(
      title: 'Atomic Notes',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      themeAnimationDuration: Duration.zero,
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
  ValueNotifier<bool>? _editorAccess;
  String? _editorOwner;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _run(_checkSession);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_busy) _run(_checkSession);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _noticeExpiry?.cancel();
    _store?.close();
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
    _editorAccess?.value = false;
  }

  Future<void> _checkSession() async {
    // Discard transient rewards and pending UI callbacks on session recheck.
    _showRewards = false;
    _editorAccess?.value = false;
    final owner = await _gateway.owner();
    if (!mounted) return;
    if (owner == _owner && _store != null) {
      _profile = await _store!.read();
      _editorAccess?.value = owner == _editorOwner;
      return;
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
    _editorAccess?.value = owner == _editorOwner;
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
      _availableSlots = null;
    });
    try {
      await action();
    } on GatewayFailure catch (error) {
      if (error.invalidSession) {
        _closeProfile();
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
      if (mounted) setState(() => _busy = false);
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
    if (!mounted) return;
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

  Future<void> _edit({ProfileNote? note, NoteKind kind = NoteKind.text}) async {
    final owner = _owner!;
    final access = ValueNotifier(true);
    _editorAccess = access;
    _editorOwner = owner;
    final updated = await showDialog<ProfileNote>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _Editor(
          access: access,
          verifySession: () => _run(_checkSession),
          note: note,
          kind: note?.kind ?? kind,
          save: (draft) async {
            final store = _store;
            if (store == null || _owner != owner) {
              throw StateError('The active profile changed');
            }
            final current = await store.read();
            if (!identical(store, _store)) {
              throw StateError('The active profile changed');
            }
            final latest = current.notes[draft.id];
            if (latest == null && draft.id == note?.id) {
              throw StateError('The note was removed');
            }
            if (latest != null &&
                (draft.id != note?.id ||
                    note == null ||
                    latest.locked ||
                    latest.deleted ||
                    latest.contentSig != note.contentSig ||
                    latest.serverVersion != note.serverVersion)) {
              throw StateError('The note changed in another tab');
            }
            final rebased = latest == null
                ? draft
                : ProfileNote.fromPortable(draft.toPortable(),
                    dirty: true,
                    serverVersion: latest.serverVersion,
                    writeRetry: latest.writeRetry,
                    syncedSig: latest.syncedSig);
            final after = await store.commit(current, [rebased]);
            if (mounted && identical(store, _store)) {
              setState(() => _profile = after);
            }
          }),
    );
    _editorAccess = null;
    _editorOwner = null;
    access.dispose();
    if (mounted && updated != null) {
      setState(() {
        _availableSlots = null;
        _status = _cooldown?.retryAt == null
            ? 'Saved in this browser. Sync to send the change.'
            : null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final notes = _profile?.notes.values.where((note) => !note.deleted).toList()
      ?..sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        return b.updatedAt.compareTo(a.updatedAt);
      });
    final signedIn = _owner != null && notes != null;
    if (signedIn && _showRewards) {
      return BrowserRewardsView(
        key: ValueKey(_owner),
        gateway: _gateway,
        owner: _owner!,
        onBack: () => setState(() => _showRewards = false),
        onSessionChanged: () => setState(() {
          _closeProfile();
          _status = 'Your session changed. Sign in to access your saved notes.';
        }),
      );
    }
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final compactHeading =
        MediaQuery.sizeOf(context).width < 420 && textScale > 1.25;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: AppSpace.xxl + AppSpace.lg * textScale,
        title: EditorialWorkspaceTitle(
          section: 'Atomic Notes / Web',
          title: 'Workspace',
          compact: compactHeading,
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(AppStroke.rule),
          child: HairRule(color: AppColors.ink),
        ),
        actions: [
          if (signedIn) ...[
            TextButton(
                onPressed: _busy ? null : () => _run(_sync),
                child: const Text('Sync')),
            MenuAnchor(
              builder: (context, controller, _) => IconButton(
                tooltip: 'Account menu',
                onPressed: _busy
                    ? null
                    : () => controller.isOpen
                        ? controller.close()
                        : controller.open(),
                icon: const Icon(Icons.account_circle_outlined),
              ),
              menuChildren: [
                MenuItemButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() => _showRewards = true),
                    child: const Text('Rewards')),
                MenuItemButton(
                    onPressed: () => _run(() async {
                          await _gateway.logout(_owner!);
                          _closeProfile();
                        }),
                    child: const Text('Sign out')),
              ],
            ),
          ],
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 840),
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpace.md,
                  AppSpace.lg,
                  AppSpace.md,
                  AppSpace.sm,
                ),
                sliver: SliverToBoxAdapter(
                  child: _buildWorkspaceStatus(signedIn),
                ),
              ),
              if (!signedIn)
                SliverPadding(
                  padding: const EdgeInsets.all(AppSpace.md),
                  sliver: SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 440),
                        child: EditorialModule(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const EditorialHeading('Your workspace'),
                              const SizedBox(height: AppSpace.sm),
                              const Text('Sign in to open your synced notes.'),
                              const SizedBox(height: AppSpace.lg),
                              _WorkspaceAction(
                                label: 'Sign in with Google',
                                onPressed: _busy
                                    ? null
                                    : () => _run(_gateway.beginLogin),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              else if (notes.isEmpty)
                const SliverPadding(
                  padding: EdgeInsets.all(AppSpace.md),
                  sliver: SliverToBoxAdapter(
                    child: EditorialModule(
                      child: Text(
                        'No notes in this browser. Use Sync to load your cloud notes.',
                      ),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpace.md,
                    0,
                    AppSpace.md,
                    AppSpace.xxl * 2,
                  ),
                  sliver: SliverList.separated(
                    itemCount: notes.length,
                    separatorBuilder: (context, index) =>
                        const SizedBox(height: AppSpace.sm),
                    itemBuilder: (_, index) {
                      final note = notes[index];
                      return _WorkspaceNoteCard(
                        note: note,
                        onOpen: note.locked || _busy
                            ? null
                            : () => _edit(note: note),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
      floatingActionButton: signedIn
          ? MenuAnchor(
              builder: (_, controller, __) => FloatingActionButton.extended(
                backgroundColor: AppColors.signal,
                foregroundColor: Colors.white,
                elevation: 0,
                highlightElevation: 0,
                shape: const RoundedRectangleBorder(
                  borderRadius: AppRadius.std,
                ),
                onPressed: _busy
                    ? null
                    : () => controller.isOpen
                        ? controller.close()
                        : controller.open(),
                icon: const Icon(Icons.add),
                label: const Text('New note'),
              ),
              menuChildren: [
                MenuItemButton(
                    onPressed: () => _edit(), child: const Text('Text note')),
                MenuItemButton(
                    onPressed: () => _edit(kind: NoteKind.todo),
                    child: const Text('Checklist')),
              ],
            )
          : null,
    );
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
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (retryAt != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(uploadCooldownMessage(retryAt)),
                    ),
                  if (_status case final message?)
                    Semantics(liveRegion: true, child: Text(message)),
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
        if (signedIn) const SectionHeader('Notes'),
      ],
    );
  }
}

class _WorkspaceAction extends StatelessWidget {
  const _WorkspaceAction({required this.label, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => FilledButton(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 48),
          shape: const RoundedRectangleBorder(borderRadius: AppRadius.std),
        ),
        onPressed: onPressed,
        child: Text(label),
      );
}

class _WorkspaceNoteCard extends StatelessWidget {
  const _WorkspaceNoteCard({required this.note, required this.onOpen});

  final ProfileNote note;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final locked = note.locked;
    final title = locked
        ? 'Locked note'
        : note.title.trim().isEmpty
            ? 'Untitled'
            : note.title;
    final preview = locked
        ? 'Open in the mobile app'
        : note.dirty
            ? 'Changes pending'
            : note.kind == NoteKind.todo
                ? '${note.items.length} checklist items'
                : note.body;
    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpace.md,
          vertical: AppSpace.sm,
        ),
        leading: Icon(locked
            ? Icons.lock_outline
            : note.kind == NoteKind.todo
                ? Icons.checklist
                : Icons.notes),
        title: Text(
          title,
          style: AppType.bodyMedium15,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: preview.isEmpty
            ? null
            : Text(preview,
                style: AppType.bodySm,
                maxLines: 2,
                overflow: TextOverflow.ellipsis),
        trailing: onOpen == null ? null : const Icon(Icons.chevron_right),
        onTap: onOpen,
      ),
    );
  }
}

class _Editor extends StatefulWidget {
  const _Editor(
      {required this.access,
      required this.verifySession,
      required this.note,
      required this.kind,
      required this.save});
  final ValueListenable<bool> access;
  final Future<void> Function() verifySession;
  final ProfileNote? note;
  final NoteKind kind;
  final Future<void> Function(ProfileNote) save;

  @override
  State<_Editor> createState() => _EditorState();
}

class _ChecklistEntry {
  _ChecklistEntry(String text, this.done)
      : controller = TextEditingController(text: text);
  final TextEditingController controller;
  bool done;
}

class _EditorState extends State<_Editor> {
  late final _title = TextEditingController(text: widget.note?.title);
  late final _body = TextEditingController(text: widget.note?.body);
  late final _items = [
    for (final item
        in widget.note?.items ?? const <({String text, bool done})>[])
      _ChecklistEntry(item.text, item.done),
  ];
  late bool _important = widget.note?.important ?? false;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    for (final item in _items) {
      item.controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save({bool copy = false}) async {
    setState(() => _saving = true);
    final note = copy ? null : widget.note;
    final now = DateTime.now().toUtc().toIso8601String();
    try {
      final draft = ProfileNote(
        id: note?.id ?? newId(),
        kind: widget.kind,
        title: _title.text,
        body: _body.text,
        items: [
          for (final item in _items)
            (text: item.controller.text, done: item.done),
        ],
        pinned: note?.pinned ?? false,
        important: _important,
        createdAt: note?.createdAt ?? now,
        updatedAt: now,
        serverVersion: note?.serverVersion ?? 0,
        syncedSig: note?.syncedSig ?? '',
        dirty: true,
      );
      validateBrowserSyncContent(draft);
      await widget.save(draft);
      if (mounted) Navigator.of(context).pop(draft);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error =
              'Could not save. The note may be too large, or it changed in another tab. Your text is still here.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: widget.access,
        builder: (context, visible, _) {
          if (!visible) {
            return PopScope(
              canPop: false,
              child: AlertDialog(
                title: const Text(
                  'Verify your account to resume',
                  style: AppType.headlineMd,
                ),
                content: const Text(
                    'Your draft is still here. Sign in to the original account and verify your session.'),
                actions: [
                  TextButton(
                    onPressed: widget.verifySession,
                    child: const Text('Check session'),
                  ),
                  TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('Discard draft and close')),
                ],
              ),
            );
          }
          return _buildEditor(context);
        },
      );

  Widget _buildEditor(BuildContext context) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text(
            widget.note == null ? 'New note' : 'Edit note',
            style: AppType.headlineMd,
          ),
          scrollable: true,
          content: SizedBox(
            width: 520,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                    controller: _title,
                    enabled: !_saving,
                    maxLength: 300,
                    decoration: const InputDecoration(labelText: 'Title')),
                TextField(
                    controller: _body,
                    enabled: !_saving,
                    maxLines: 8,
                    minLines: 3,
                    decoration: const InputDecoration(labelText: 'Body')),
                if (widget.kind == NoteKind.todo) ...[
                  for (var index = 0; index < _items.length; index++)
                    Row(
                      key: ObjectKey(_items[index]),
                      children: [
                        Checkbox(
                          semanticLabel: 'Item ${index + 1} complete',
                          value: _items[index].done,
                          onChanged: _saving
                              ? null
                              : (value) => setState(
                                  () => _items[index].done = value ?? false),
                        ),
                        Expanded(
                            child: TextField(
                                controller: _items[index].controller,
                                enabled: !_saving,
                                decoration: InputDecoration(
                                    labelText: 'Item ${index + 1}'))),
                      ],
                    ),
                  TextButton(
                      onPressed: _saving || _items.length >= 100
                          ? null
                          : () => setState(
                              () => _items.add(_ChecklistEntry('', false))),
                      child: const Text('Add checklist item')),
                ],
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Important'),
                  value: _important,
                  onChanged: _saving
                      ? null
                      : (value) => setState(() => _important = value),
                ),
                if (_error case final message?)
                  Semantics(liveRegion: true, child: Text(message)),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: _saving ? null : () => Navigator.of(context).pop(),
                child: const Text('Cancel')),
            if (_error != null && widget.note != null)
              TextButton(
                  onPressed: _saving ? null : () => _save(copy: true),
                  child: const Text('Save as copy')),
            _WorkspaceAction(
                onPressed: _saving ? null : () => _save(), label: 'Save'),
          ],
        ),
      );
}

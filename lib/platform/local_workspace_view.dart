import 'package:flutter/material.dart';

import '../database/note.dart' show NoteKind, newId;
import '../theme/app_tokens.dart';
import '../theme/app_theme.dart';
import '../theme/editorial.dart';
import 'local_notes_store.dart';
import 'local_notes_store_client.dart';

/// Root widget for the explicit opt-in offline browser workspace (C40).
///
/// Strictly device-local: zero auth, zero gateway/sync calls, zero vault unlock
/// UI, and zero backup activation. Reuses Technical Editorial tokens.
class LocalWorkspaceApp extends StatelessWidget {
  const LocalWorkspaceApp({
    this.storeFactory,
    super.key,
  });

  final Future<LocalNotesStore> Function()? storeFactory;

  @override
  Widget build(BuildContext context) {
    final base = AppTheme.light;
    final focusTheme = base.copyWith(
      focusColor: AppColors.signal.withValues(alpha: 0.14),
      hoverColor: AppColors.ink.withValues(alpha: 0.05),
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Atomic Notes — Local Workspace',
      theme: focusTheme,
      home: LocalWorkspaceScreen(storeFactory: storeFactory),
    );
  }
}

enum _LoadPhase { loading, ready, unavailable }

class _EditorSession {
  _EditorSession({
    required this.draftId,
    required this.kind,
    this.original,
  });

  final String draftId;
  final NoteKind kind;
  final LocalNoteRecord? original;

  bool get isNew => original == null;
}

class LocalWorkspaceScreen extends StatefulWidget {
  const LocalWorkspaceScreen({
    this.storeFactory,
    super.key,
  });

  final Future<LocalNotesStore> Function()? storeFactory;

  @override
  State<LocalWorkspaceScreen> createState() => _LocalWorkspaceScreenState();
}

class _LocalWorkspaceScreenState extends State<LocalWorkspaceScreen> {
  static const double _wideBreakpoint = 840;

  LocalNotesStore? _store;
  _LoadPhase _phase = _LoadPhase.loading;
  LocalNotesSnapshot _snapshot = LocalNotesSnapshot(const <LocalNoteRecord>[]);
  String? _statusMessage;
  String? _errorMessage;
  bool _busy = false;
  bool _disposed = false;
  int _generation = 0;

  _EditorSession? _activeEditor;
  final ValueNotifier<bool> _editorDirty = ValueNotifier<bool>(false);
  final GlobalKey<_LocalNoteEditorState> _editorKey =
      GlobalKey<_LocalNoteEditorState>();

  @override
  void initState() {
    super.initState();
    _loadWorkspace();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _editorDirty.dispose();
    _store?.close();
    _store = null;
    super.dispose();
  }

  Future<void> _loadWorkspace() async {
    final opGen = ++_generation;
    if (mounted) {
      setState(() {
        _phase = _LoadPhase.loading;
        _errorMessage = null;
        _statusMessage = null;
      });
    }
    try {
      var store = _store;
      if (store == null) {
        final opened = await (widget.storeFactory ?? openLocalNotesStore)();
        if (_disposed || opGen != _generation) {
          opened.close();
          return;
        }
        store = opened;
        _store = opened;
      }
      final snap = await store.readSnapshot();
      if (_disposed || opGen != _generation) return;
      setState(() {
        _snapshot = snap;
        _phase = _LoadPhase.ready;
        _errorMessage = null;
      });
    } on LocalStoreException catch (error) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _phase = _LoadPhase.unavailable;
        _errorMessage = _describeFailure(error.code);
      });
    } catch (_) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _phase = _LoadPhase.unavailable;
        _errorMessage =
            'Local browser storage could not be opened. Check site data settings and retry.';
      });
    }
  }

  Future<void> _refresh() async {
    final store = _store;
    if (store == null || _busy) {
      await _loadWorkspace();
      return;
    }
    final opGen = ++_generation;
    setState(() {
      _busy = true;
      _errorMessage = null;
    });
    try {
      final snap = await store.readSnapshot();
      if (_disposed || opGen != _generation) return;
      setState(() {
        _snapshot = snap;
        _phase = _LoadPhase.ready;
        _statusMessage = 'Refreshed from this browser.';
      });
    } on LocalStoreException catch (error) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _errorMessage = _describeFailure(error.code);
      });
    } catch (_) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _errorMessage =
            'Could not refresh local notes from browser storage. Try again.';
      });
    } finally {
      if (!_disposed && opGen == _generation && mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<bool> _confirmDiscardIfDirty() async {
    if (_activeEditor == null || !_editorDirty.value) return true;
    final discard = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Discard unsaved changes?'),
        content: const Text(
          'Your latest edits have not been saved to this browser yet.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep editing'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    return discard == true;
  }

  Future<void> _openCreate(NoteKind kind) async {
    if (_busy || _phase != _LoadPhase.ready) return;
    if (!await _confirmDiscardIfDirty() || !mounted) return;
    _editorDirty.value = false;
    setState(() {
      _activeEditor = _EditorSession(draftId: newId(), kind: kind);
      _statusMessage = null;
      _errorMessage = null;
    });
  }

  Future<void> _openEdit(LocalNoteRecord record) async {
    if (_busy || !record.isEditable) return;
    if (_activeEditor?.original?.id == record.id &&
        _activeEditor?.original?.contentSig == record.contentSig) {
      return;
    }
    if (!await _confirmDiscardIfDirty() || !mounted) return;
    _editorDirty.value = false;
    setState(() {
      _activeEditor = _EditorSession(
        draftId: record.id,
        kind: record.kind,
        original: record,
      );
      _statusMessage = null;
      _errorMessage = null;
    });
  }

  Future<void> _closeEditor({bool force = false}) async {
    if (!force && !await _confirmDiscardIfDirty()) return;
    if (!mounted) return;
    _editorDirty.value = false;
    setState(() {
      _activeEditor = null;
    });
  }

  Future<LocalNotesSnapshot?> _saveDraft(
    _EditorSession session,
    LocalNoteDraft draft, {
    required bool saveAsCopy,
  }) async {
    final store = _store;
    if (store == null) {
      throw const LocalStoreException(LocalStoreFailure.unavailable);
    }
    final opGen = ++_generation;
    setState(() {
      _busy = true;
      _errorMessage = null;
      _statusMessage = 'Saving to this browser...';
    });
    try {
      final targetId = saveAsCopy ? newId() : draft.id;
      final LocalNotesSnapshot updated;
      if (saveAsCopy || session.original == null) {
        final targetDraft = saveAsCopy
            ? LocalNoteDraft(
                id: targetId,
                kind: draft.kind,
                title: draft.title,
                body: draft.body,
                items: draft.items,
                pinned: draft.pinned,
                important: draft.important,
              )
            : draft;
        updated = await store.createNote(targetDraft);
      } else {
        updated = await store.updateNote(
          expected: session.original!,
          draft: draft,
        );
      }
      if (_disposed || opGen != _generation) return null;
      _editorDirty.value = false;
      final savedRecord = updated.byId(targetId);
      setState(() {
        _snapshot = updated;
        _statusMessage = saveAsCopy
            ? 'Saved as a copy in this browser.'
            : 'Saved in this browser.';
        if (savedRecord != null && savedRecord.isEditable) {
          _activeEditor = _EditorSession(
            draftId: savedRecord.id,
            kind: savedRecord.kind,
            original: savedRecord,
          );
        } else {
          _activeEditor = null;
        }
      });
      return updated;
    } on LocalStoreException {
      if (!_disposed && opGen == _generation && mounted) {
        setState(() {
          _statusMessage = null;
        });
      }
      rethrow;
    } finally {
      if (!_disposed && opGen == _generation && mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _reloadNewerForEditor(_EditorSession session) async {
    final store = _store;
    if (store == null || _busy) return;
    final opGen = ++_generation;
    setState(() {
      _busy = true;
      _errorMessage = null;
    });
    try {
      final snap = await store.readSnapshot();
      if (_disposed || opGen != _generation) return;
      final fresh =
          session.original == null ? null : snap.byId(session.original!.id);
      _editorDirty.value = false;
      setState(() {
        _snapshot = snap;
        if (fresh != null && fresh.isEditable) {
          _activeEditor = _EditorSession(
            draftId: fresh.id,
            kind: fresh.kind,
            original: fresh,
          );
          _statusMessage = 'Loaded newer version from this browser.';
        } else {
          _activeEditor = null;
          _statusMessage = 'That note is no longer editable in this browser.';
        }
      });
    } on LocalStoreException catch (error) {
      if (_disposed || opGen != _generation) return;
      setState(() => _errorMessage = _describeFailure(error.code));
    } finally {
      if (!_disposed && opGen == _generation && mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _confirmAndDelete(LocalNoteRecord record) async {
    if (_busy || !record.isEditable) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete note?'),
        content: const Text(
          'This marks the note as deleted in this browser and removes it from your note list.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.error,
              foregroundColor: AppColors.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final store = _store;
    if (store == null) return;
    final opGen = ++_generation;
    setState(() {
      _busy = true;
      _errorMessage = null;
      _statusMessage = 'Deleting from this browser...';
    });
    try {
      final updated = await store.deleteNote(expected: record);
      if (_disposed || opGen != _generation) return;
      _editorDirty.value = false;
      setState(() {
        _snapshot = updated;
        if (_activeEditor?.original?.id == record.id) {
          _activeEditor = null;
        }
        _statusMessage = 'Deleted in this browser.';
      });
    } on LocalStoreException catch (error) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _statusMessage = null;
        _errorMessage = _describeFailure(error.code);
      });
    } catch (_) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _statusMessage = null;
        _errorMessage =
            'Could not delete the note from browser storage. Your note is unchanged.';
      });
    } finally {
      if (!_disposed && opGen == _generation && mounted) {
        setState(() => _busy = false);
      }
    }
  }

  String _describeFailure(LocalStoreFailure code) => switch (code) {
        LocalStoreFailure.unavailable =>
          'Local browser storage is unavailable. Check browser permissions or site data settings and retry.',
        LocalStoreFailure.storageError =>
          'Browser storage could not complete that action. Your draft is still here; try again.',
        LocalStoreFailure.storageLimit =>
          'Browser storage limit reached. Shorten or remove items and retry; your draft is still here.',
        LocalStoreFailure.conflict =>
          'This note changed in another tab or window. Reload the newer version or save your draft as a copy.',
        LocalStoreFailure.deletedOrMissing =>
          'This note was deleted or is no longer present. Reload your list or save your draft as a copy.',
        LocalStoreFailure.locked =>
          'Locked notes cannot be opened, edited, or deleted in this local mode.',
        LocalStoreFailure.unsupported =>
          'This note uses content outside this editor’s supported limits and is read-only.',
        LocalStoreFailure.invalidDraft =>
          'Check note length limits (title up to 300 chars, checklist up to 100 items) and try again.',
        LocalStoreFailure.closed =>
          'Local storage was closed. Retry to reopen your browser notes.',
      };

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= _wideBreakpoint;
        final showMobileEditor = !isWide && _activeEditor != null;
        return PopScope(
          canPop: !showMobileEditor,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && showMobileEditor) {
              _closeEditor();
            }
          },
          child: Scaffold(
            backgroundColor: AppColors.paper,
            body: SafeArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _buildHeader(
                    showBack: showMobileEditor,
                    compact: constraints.maxWidth < 480,
                  ),
                  const HairRule(color: AppColors.ink),
                  if (_busy) const LinearProgressIndicator(minHeight: 2),
                  Expanded(
                    child: switch (_phase) {
                      _LoadPhase.loading => _buildLoading(),
                      _LoadPhase.unavailable => _buildUnavailable(),
                      _LoadPhase.ready => isWide
                          ? _buildWideBody()
                          : (showMobileEditor
                              ? _buildEditorPane(_activeEditor!)
                              : _buildListPane()),
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader({required bool showBack, required bool compact}) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpace.md,
        vertical: AppSpace.sm + 4,
      ),
      child: Row(
        children: <Widget>[
          if (showBack) ...<Widget>[
            IconButton(
              tooltip: 'Back to notes',
              onPressed: _busy ? null : () => _closeEditor(),
              icon: const Icon(Icons.arrow_back),
            ),
            const SizedBox(width: AppSpace.xs),
          ],
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                MonoLabel('ATOMIC NOTES / LOCAL WEB'),
                SizedBox(height: 2),
                EditorialHeading(
                  'Offline Workspace',
                  style: AppType.headlineMd,
                  maxLines: 1,
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpace.sm),
          if (_phase == _LoadPhase.ready)
            compact
                ? IconButton(
                    tooltip: 'Refresh notes',
                    onPressed: _busy ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  )
                : OutlinedButton.icon(
                    onPressed: _busy ? null : _refresh,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('Refresh'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.md,
                        vertical: AppSpace.sm,
                      ),
                    ),
                  ),
        ],
      ),
    );
  }

  Widget _buildLocalNotice() {
    return const EditorialModule(
      padding: EdgeInsets.all(AppSpace.sm + 4),
      fill: AppColors.surfaceLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: AppSpace.xs,
            runSpacing: AppSpace.xs,
            children: <Widget>[
              DataChip('Local only', active: true),
              DataChip('Cloud sync unavailable'),
            ],
          ),
          SizedBox(height: AppSpace.sm),
          Text(
            'Notes are saved in this browser’s site data only. Clearing browser data removes local notes. Google sign-in and Drive sync are unavailable in this mode.',
            style: AppType.bodySm,
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBanner() {
    final error = _errorMessage;
    final status = _statusMessage;
    if (error == null && status == null) return const SizedBox.shrink();
    final isError = error != null;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpace.sm),
      child: Semantics(
        liveRegion: true,
        child: EditorialModule(
          padding: const EdgeInsets.all(AppSpace.sm + 4),
          fill: isError ? AppColors.errorContainer : AppColors.surfaceLowest,
          accent: !isError,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                isError ? Icons.error_outline : Icons.check_circle_outline,
                size: 18,
                color: isError ? AppColors.onErrorContainer : AppColors.signal,
              ),
              const SizedBox(width: AppSpace.sm),
              Expanded(
                child: Text(
                  isError ? error : status!,
                  style: AppType.bodySm.copyWith(
                    color: isError
                        ? AppColors.onErrorContainer
                        : AppColors.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLoading() {
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(AppSpace.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircularProgressIndicator(),
            SizedBox(height: AppSpace.md),
            Text('Loading local notes...', style: AppType.bodyMd),
          ],
        ),
      ),
    );
  }

  Widget _buildUnavailable() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpace.lg),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: EditorialModule(
            fill: AppColors.surfaceLowest,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const MonoLabel('STORAGE UNAVAILABLE', color: AppColors.error),
                const SizedBox(height: AppSpace.sm),
                Text(
                  _errorMessage ?? 'Local storage could not be opened.',
                  style: AppType.bodyMd,
                ),
                const SizedBox(height: AppSpace.md),
                ElevatedButton.icon(
                  onPressed: _loadWorkspace,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWideBody() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(
          width: 360,
          child: _buildListPane(),
        ),
        Container(width: AppStroke.rule, color: AppColors.outlineVariant),
        Expanded(
          child: _activeEditor != null
              ? _buildEditorPane(_activeEditor!)
              : _buildEmptyEditorHint(),
        ),
      ],
    );
  }

  Widget _buildEmptyEditorHint() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpace.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const MonoLabel('READY'),
              const SizedBox(height: AppSpace.xs),
              const EditorialHeading(
                'Select a note or start fresh',
                style: AppType.headlineSm,
              ),
              const SizedBox(height: AppSpace.sm),
              const Text(
                'Create a text note or checklist. Changes stay inside this browser until you explicitly delete them.',
                style: AppType.bodyMd,
              ),
              const SizedBox(height: AppSpace.lg),
              Wrap(
                spacing: AppSpace.sm,
                runSpacing: AppSpace.sm,
                children: <Widget>[
                  ElevatedButton.icon(
                    onPressed: _busy ? null : () => _openCreate(NoteKind.text),
                    icon: const Icon(Icons.note_add_outlined, size: 18),
                    label: const Text('New text note'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : () => _openCreate(NoteKind.todo),
                    icon: const Icon(Icons.checklist_outlined, size: 18),
                    label: const Text('New checklist'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildListPane() {
    final visible = _snapshot.visibleNotes;
    return CustomScrollView(
      slivers: <Widget>[
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.md,
            AppSpace.md,
            AppSpace.md,
            AppSpace.sm,
          ),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _buildLocalNotice(),
                _buildStatusBanner(),
                const SizedBox(height: AppSpace.md),
                Wrap(
                  spacing: AppSpace.sm,
                  runSpacing: AppSpace.sm,
                  children: <Widget>[
                    ElevatedButton.icon(
                      onPressed:
                          _busy ? null : () => _openCreate(NoteKind.text),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('Text note'),
                    ),
                    OutlinedButton.icon(
                      onPressed:
                          _busy ? null : () => _openCreate(NoteKind.todo),
                      icon: const Icon(Icons.checklist, size: 18),
                      label: const Text('Checklist'),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpace.md),
                SectionHeader('Notes (${visible.length})'),
              ],
            ),
          ),
        ),
        if (visible.isEmpty)
          const SliverPadding(
            padding: EdgeInsets.fromLTRB(
              AppSpace.md,
              AppSpace.xs,
              AppSpace.md,
              AppSpace.lg,
            ),
            sliver: SliverToBoxAdapter(
              child: EditorialModule(
                fill: AppColors.surfaceLowest,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    MonoLabel('EMPTY'),
                    SizedBox(height: AppSpace.xs),
                    Text('No local notes yet.', style: AppType.bodyMedium15),
                    SizedBox(height: AppSpace.xs),
                    Text(
                      'Use Text note or Checklist above to create your first note in this browser.',
                      style: AppType.bodySm,
                    ),
                  ],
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
              AppSpace.lg,
            ),
            sliver: SliverList.separated(
              itemCount: visible.length,
              separatorBuilder: (_, __) => const SizedBox(height: AppSpace.sm),
              itemBuilder: (context, index) => _buildNoteCard(
                visible[index],
                selected: _activeEditor?.original?.id == visible[index].id,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildNoteCard(LocalNoteRecord record, {required bool selected}) {
    if (record.locked) {
      return Semantics(
        label:
            'Locked note. Protected on this device. Unavailable in local mode.',
        child: const EditorialModule(
          padding: EdgeInsets.all(AppSpace.sm + 4),
          fill: AppColors.surfaceHigh,
          child: Row(
            children: <Widget>[
              Icon(Icons.lock_outline, size: 18, color: AppColors.slateData),
              SizedBox(width: AppSpace.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('Locked note', style: AppType.bodyMedium15),
                    SizedBox(height: 2),
                    Text(
                      'Protected on this device. Unlock is unavailable here.',
                      style: AppType.bodySm,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (record.unsupported) {
      return Semantics(
        label: 'Unsupported note format. Read only in local mode.',
        child: const EditorialModule(
          padding: EdgeInsets.all(AppSpace.sm + 4),
          fill: AppColors.surfaceHigh,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              DataChip('Read only'),
              SizedBox(height: AppSpace.xs),
              Text(
                'Unsupported note format',
                style: AppType.bodyMedium15,
              ),
              SizedBox(height: 2),
              Text(
                'This record exceeds local editor limits and will not be altered.',
                style: AppType.bodySm,
              ),
            ],
          ),
        ),
      );
    }

    final displayTitle =
        record.title.trim().isEmpty ? 'Untitled' : record.title.trim();
    final kindLabel = record.kind == NoteKind.todo ? 'Checklist' : 'Text';
    final subtitle = record.kind == NoteKind.todo
        ? '${record.doneCount}/${record.items.length} done'
        : record.preview;

    return Material(
      color: selected ? AppColors.surfaceLowest : AppColors.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.std,
        side: BorderSide(
          color: selected ? AppColors.signal : AppColors.outlineVariant,
          width: selected ? AppStroke.offset : AppStroke.rule,
        ),
      ),
      child: InkWell(
        borderRadius: AppRadius.std,
        focusColor: AppColors.signal.withValues(alpha: 0.14),
        onTap: _busy ? null : () => _openEdit(record),
        child: Padding(
          padding: const EdgeInsets.all(AppSpace.sm + 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Wrap(
                spacing: AppSpace.xs,
                runSpacing: AppSpace.xs,
                children: <Widget>[
                  DataChip(kindLabel,
                      active: selected, activeColor: AppColors.signal),
                  if (record.pinned) const DataChip('Pinned'),
                  if (record.important) const DataChip('Important'),
                ],
              ),
              const SizedBox(height: AppSpace.xs + 2),
              Text(
                displayTitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppType.bodyMedium15,
              ),
              if (subtitle.isNotEmpty) ...<Widget>[
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.bodySm,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEditorPane(_EditorSession session) {
    return _LocalNoteEditor(
      key: ValueKey<String>(
        '${session.draftId}:${session.original?.contentSig ?? "new"}:${session.original?.updatedAt ?? "0"}',
      ),
      editorKey: _editorKey,
      session: session,
      busy: _busy,
      dirtyNotifier: _editorDirty,
      describeFailure: _describeFailure,
      onSave: (draft, {required bool saveAsCopy}) =>
          _saveDraft(session, draft, saveAsCopy: saveAsCopy),
      onDelete: session.original == null
          ? null
          : () => _confirmAndDelete(session.original!),
      onCancel: () => _closeEditor(),
      onReloadNewer: () => _reloadNewerForEditor(session),
    );
  }
}

class _EditableTodoItem {
  _EditableTodoItem({required String text, required this.done})
      : controller = TextEditingController(text: text);

  final TextEditingController controller;
  bool done;
}

class _LocalNoteEditor extends StatefulWidget {
  const _LocalNoteEditor({
    required this.editorKey,
    required this.session,
    required this.busy,
    required this.dirtyNotifier,
    required this.describeFailure,
    required this.onSave,
    required this.onDelete,
    required this.onCancel,
    required this.onReloadNewer,
    super.key,
  });

  final GlobalKey<_LocalNoteEditorState> editorKey;
  final _EditorSession session;
  final bool busy;
  final ValueNotifier<bool> dirtyNotifier;
  final String Function(LocalStoreFailure) describeFailure;
  final Future<LocalNotesSnapshot?> Function(
    LocalNoteDraft draft, {
    required bool saveAsCopy,
  }) onSave;
  final Future<void> Function()? onDelete;
  final Future<void> Function() onCancel;
  final Future<void> Function() onReloadNewer;

  @override
  State<_LocalNoteEditor> createState() => _LocalNoteEditorState();
}

class _LocalNoteEditorState extends State<_LocalNoteEditor> {
  late final TextEditingController _title =
      TextEditingController(text: widget.session.original?.title ?? '');
  late final TextEditingController _body =
      TextEditingController(text: widget.session.original?.body ?? '');
  late final List<_EditableTodoItem> _items = <_EditableTodoItem>[
    for (final item
        in widget.session.original?.items ?? const <LocalTodoItem>[])
      _EditableTodoItem(text: item.text, done: item.done),
  ];
  late bool _pinned = widget.session.original?.pinned ?? false;
  late bool _important = widget.session.original?.important ?? false;
  bool _saving = false;
  String? _error;
  bool _isConflict = false;

  @override
  void initState() {
    super.initState();
    _title.addListener(_markDirty);
    _body.addListener(_markDirty);
    for (final item in _items) {
      item.controller.addListener(_markDirty);
    }
  }

  @override
  void dispose() {
    _title.removeListener(_markDirty);
    _body.removeListener(_markDirty);
    _title.dispose();
    _body.dispose();
    for (final item in _items) {
      item.controller.removeListener(_markDirty);
      item.controller.dispose();
    }
    super.dispose();
  }

  void _markDirty() {
    if (!widget.dirtyNotifier.value) {
      widget.dirtyNotifier.value = true;
    }
  }

  LocalNoteDraft _buildDraft() => LocalNoteDraft(
        id: widget.session.draftId,
        kind: widget.session.kind,
        title: _title.text,
        body: _body.text,
        items: <LocalTodoItem>[
          for (final item in _items)
            LocalTodoItem(text: item.controller.text, done: item.done),
        ],
        pinned: _pinned,
        important: _important,
      );

  Future<void> _submit({bool saveAsCopy = false}) async {
    if (_saving || widget.busy) return;
    setState(() {
      _saving = true;
      _error = null;
      _isConflict = false;
    });
    try {
      await widget.onSave(_buildDraft(), saveAsCopy: saveAsCopy);
    } on LocalStoreException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = widget.describeFailure(error.code);
        _isConflict = error.code == LocalStoreFailure.conflict ||
            error.code == LocalStoreFailure.deletedOrMissing;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error =
            'Could not save this note to browser storage. Your draft is still here.';
      });
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  void _addItem() {
    if (_items.length >= kLocalMaxChecklistItems) return;
    final item = _EditableTodoItem(text: '', done: false);
    item.controller.addListener(_markDirty);
    setState(() => _items.add(item));
    _markDirty();
  }

  void _moveItem(int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= _items.length) return;
    setState(() {
      final item = _items.removeAt(index);
      _items.insert(target, item);
    });
    _markDirty();
  }

  void _removeItem(int index) {
    setState(() {
      final removed = _items.removeAt(index);
      removed.controller.removeListener(_markDirty);
      removed.controller.dispose();
    });
    _markDirty();
  }

  @override
  Widget build(BuildContext context) {
    final disabled = _saving || widget.busy;
    final isTodo = widget.session.kind == NoteKind.todo;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpace.md),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      MonoLabel(
                        widget.session.isNew
                            ? 'NEW ${isTodo ? 'CHECKLIST' : 'TEXT NOTE'}'
                            : 'EDIT ${isTodo ? 'CHECKLIST' : 'TEXT NOTE'}',
                      ),
                      const SizedBox(height: 2),
                      const Text(
                        'Device-local note',
                        style: AppType.bodySm,
                      ),
                    ],
                  ),
                ),
                if (widget.onDelete != null)
                  OutlinedButton.icon(
                    onPressed: disabled ? null : widget.onDelete,
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('Delete'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.error,
                      side: const BorderSide(
                        color: AppColors.error,
                        width: AppStroke.hairline,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: AppSpace.md),
            TextField(
              controller: _title,
              enabled: !disabled,
              maxLength: kLocalMaxTitleLength,
              decoration: const InputDecoration(
                labelText: 'Title',
                hintText: 'Note title',
              ),
            ),
            const SizedBox(height: AppSpace.sm),
            TextField(
              controller: _body,
              enabled: !disabled,
              minLines: isTodo ? 2 : 8,
              maxLines: null,
              keyboardType: TextInputType.multiline,
              decoration: InputDecoration(
                labelText: isTodo ? 'Notes (optional)' : 'Body',
                hintText: isTodo ? 'Optional context...' : 'Write your note...',
              ),
            ),
            if (isTodo) ...<Widget>[
              const SizedBox(height: AppSpace.lg),
              SectionHeader(
                'Checklist (${_items.length})',
                trailing: TextButton.icon(
                  onPressed:
                      disabled || _items.length >= kLocalMaxChecklistItems
                          ? null
                          : _addItem,
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Add item'),
                ),
              ),
              const SizedBox(height: AppSpace.sm),
              for (var i = 0; i < _items.length; i++)
                Padding(
                  key: ObjectKey(_items[i]),
                  padding: const EdgeInsets.only(bottom: AppSpace.sm),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: <Widget>[
                          Checkbox(
                            semanticLabel: 'Item ${i + 1} complete',
                            value: _items[i].done,
                            onChanged: disabled
                                ? null
                                : (value) {
                                    setState(
                                      () => _items[i].done = value ?? false,
                                    );
                                    _markDirty();
                                  },
                          ),
                          Expanded(
                            child: TextField(
                              controller: _items[i].controller,
                              enabled: !disabled,
                              decoration: InputDecoration(
                                labelText: 'Item ${i + 1}',
                              ),
                            ),
                          ),
                        ],
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Wrap(
                          spacing: 2,
                          children: <Widget>[
                            IconButton(
                              tooltip: 'Move item ${i + 1} up',
                              visualDensity: VisualDensity.compact,
                              onPressed: disabled || i == 0
                                  ? null
                                  : () => _moveItem(i, -1),
                              icon: const Icon(Icons.arrow_upward, size: 18),
                            ),
                            IconButton(
                              tooltip: 'Move item ${i + 1} down',
                              visualDensity: VisualDensity.compact,
                              onPressed: disabled || i == _items.length - 1
                                  ? null
                                  : () => _moveItem(i, 1),
                              icon: const Icon(Icons.arrow_downward, size: 18),
                            ),
                            IconButton(
                              tooltip: 'Remove item ${i + 1}',
                              visualDensity: VisualDensity.compact,
                              onPressed: disabled ? null : () => _removeItem(i),
                              icon: const Icon(Icons.close, size: 18),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            const SizedBox(height: AppSpace.md),
            Wrap(
              spacing: AppSpace.lg,
              runSpacing: AppSpace.xs,
              children: <Widget>[
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Switch(
                      value: _pinned,
                      onChanged: disabled
                          ? null
                          : (value) {
                              setState(() => _pinned = value);
                              _markDirty();
                            },
                    ),
                    const Text('Pinned', style: AppType.bodyMd),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Switch(
                      value: _important,
                      onChanged: disabled
                          ? null
                          : (value) {
                              setState(() => _important = value);
                              _markDirty();
                            },
                    ),
                    const Text('Important', style: AppType.bodyMd),
                  ],
                ),
              ],
            ),
            if (_error case final message?) ...<Widget>[
              const SizedBox(height: AppSpace.md),
              Semantics(
                liveRegion: true,
                child: EditorialModule(
                  fill: AppColors.errorContainer,
                  padding: const EdgeInsets.all(AppSpace.sm + 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        message,
                        style: AppType.bodySm
                            .copyWith(color: AppColors.onErrorContainer),
                      ),
                      if (_isConflict) ...<Widget>[
                        const SizedBox(height: AppSpace.sm),
                        Wrap(
                          spacing: AppSpace.sm,
                          runSpacing: AppSpace.sm,
                          children: <Widget>[
                            if (widget.session.original != null)
                              OutlinedButton(
                                onPressed:
                                    disabled ? null : widget.onReloadNewer,
                                child: const Text('Reload newer version'),
                              ),
                            ElevatedButton(
                              onPressed: disabled
                                  ? null
                                  : () => _submit(saveAsCopy: true),
                              child: const Text('Save as copy'),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: AppSpace.lg),
            Wrap(
              spacing: AppSpace.sm,
              runSpacing: AppSpace.sm,
              alignment: WrapAlignment.end,
              children: <Widget>[
                OutlinedButton(
                  onPressed: disabled ? null : widget.onCancel,
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.signal,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: disabled ? null : () => _submit(),
                  child: _saving
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor:
                                AlwaysStoppedAnimation<Color>(Colors.white),
                          ),
                        )
                      : const Text('Save'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';

import '../database/note.dart' show NoteKind, newId;
import '../theme/app_tokens.dart';
import '../theme/appearance.dart';
import '../theme/atomic_icons.dart';
import '../theme/editorial.dart';
import 'local_note_document.dart';
import 'local_note_image_viewer.dart';
import 'local_note_media.dart';
import 'local_note_rich_controller.dart';
import 'local_notes_store.dart';
import 'local_notes_store_client.dart';
import 'local_workspace_commands.dart';
import 'local_workspace_search.dart';

/// Root widget for the explicit opt-in offline browser workspace (C40–C43).
///
/// Strictly device-local: zero auth, zero gateway/sync calls, zero vault unlock
/// UI, and zero backup activation. Uses the same visual system as the signed-in entry.
class LocalWorkspaceApp extends StatelessWidget {
  const LocalWorkspaceApp({
    this.storeFactory,
    this.imageAdapter,
    super.key,
  });

  final Future<LocalNotesStore> Function()? storeFactory;
  final LocalEditorImageAdapter? imageAdapter;

  @override
  Widget build(BuildContext context) {
    return AtomicWebApp(
      title: 'Atomic Notes - Local Workspace',
      home: LocalWorkspaceScreen(
        storeFactory: storeFactory,
        imageAdapter: imageAdapter,
      ),
    );
  }
}

enum _LoadPhase { loading, ready, unavailable }

enum _EditorFocusTarget { title, save }

class _EditorSession {
  _EditorSession({
    required this.draftId,
    required this.kind,
    this.original,
    this.initialFocus = _EditorFocusTarget.title,
  });

  final String draftId;
  final NoteKind kind;
  final LocalNoteRecord? original;
  final _EditorFocusTarget initialFocus;
  final GlobalKey<_LocalNoteEditorState> editorKey =
      GlobalKey<_LocalNoteEditorState>();

  bool get isNew => original == null;
}

/// UI hooks only. The shared editor never opens a session or triggers a sync.
class WorkspaceAccount {
  const WorkspaceAccount(
      {required this.actions,
      required this.notice,
      this.syncSummary,
      required this.snapshot,
      required this.pending,
      required this.busy});
  final List<Widget> Function(bool editing) actions;
  final Widget notice;
  final String? syncSummary;
  final LocalNotesSnapshot snapshot;
  final Set<String> pending;
  final bool busy;
}

class LocalWorkspaceScreen extends StatefulWidget {
  const LocalWorkspaceScreen({
    this.account,
    this.storeFactory,
    this.imageAdapter,
    super.key,
  });

  final WorkspaceAccount? account;
  final Future<LocalNotesStore> Function()? storeFactory;
  final LocalEditorImageAdapter? imageAdapter;

  @override
  State<LocalWorkspaceScreen> createState() => WorkspaceScreenState();
}

class WorkspaceScreenState extends State<LocalWorkspaceScreen> {
  bool get editing => _activeEditor != null || _busy || _mediaBusy;
  bool _browseWhileEditing = false;
  static const double _wideBreakpoint = 840;

  LocalNotesStore? _store;
  _LoadPhase _phase = _LoadPhase.loading;
  LocalSearchQuery _searchQuery = const LocalSearchQuery();
  int _snapshotRevision = 0;
  int _queryRevision = 0;
  LocalWorkspaceSearchIndex _searchIndex = LocalWorkspaceSearchIndex.empty();
  LocalSearchResult _searchResult = LocalSearchResult.empty();
  bool _filtersExpanded = false;
  String _lastSearchText = '';
  String? _statusMessage;
  String? _errorMessage;
  bool _busy = false;
  String? _busyLabel;
  bool _mediaBusy = false;
  bool _disposed = false;
  bool _dialogOpen = false;
  int _generation = 0;
  int _scrollGen = 0;

  _EditorSession? _activeEditor;
  final ValueNotifier<bool> _editorDirty = ValueNotifier<bool>(false);
  final ScrollController _listScrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFieldFocus = FocusNode(debugLabel: 'c42-search');
  final FocusNode _newTextButtonFocus = FocusNode(debugLabel: 'c41-new-text');
  final FocusNode _newChecklistButtonFocus =
      FocusNode(debugLabel: 'c41-new-checklist');
  final FocusNode _refreshButtonFocus = FocusNode(debugLabel: 'c41-refresh');
  final FocusNode _shortcutsButtonFocus =
      FocusNode(debugLabel: 'c41-shortcuts');
  final Map<String, FocusNode> _noteFocusNodes = <String, FocusNode>{};
  String? _returnNoteId;
  NoteKind _returnKind = NoteKind.text;

  List<LocalNoteRecord> get _visibleListNotes => _searchResult.items;

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onSearchTextChanged);
    _loadWorkspace();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _scrollGen++;
    _searchIndex = LocalWorkspaceSearchIndex.empty();
    _searchResult = LocalSearchResult.empty();
    _searchController.removeListener(_onSearchTextChanged);
    _searchController.dispose();
    _searchFieldFocus.dispose();
    for (final node in _noteFocusNodes.values) {
      node.dispose();
    }
    _noteFocusNodes.clear();
    _newTextButtonFocus.dispose();
    _newChecklistButtonFocus.dispose();
    _refreshButtonFocus.dispose();
    _shortcutsButtonFocus.dispose();
    _listScrollController.dispose();
    _editorDirty.dispose();
    _store?.close();
    _store = null;
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant LocalWorkspaceScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final account = widget.account;
    if (account != null &&
        !identical(oldWidget.account?.snapshot, account.snapshot) &&
        _phase == _LoadPhase.ready &&
        !_busy) {
      _syncNoteFocusNodes(account.snapshot);
      _rebuildIndexAndSearch(account.snapshot);
      _statusMessage = null;
    }
  }

  void _rebuildIndexAndSearch(LocalNotesSnapshot snap) {
    final snapRev = ++_snapshotRevision;
    _searchIndex = LocalWorkspaceSearchIndex.fromSnapshot(
      snap,
      snapshotRevision: snapRev,
      previous: _searchIndex,
    );
    final candidate = _searchIndex.evaluate(_searchQuery);
    if (shouldApplySearchResult(
      candidate: candidate,
      currentQueryRevision: _queryRevision,
      currentSnapshotRevision: _snapshotRevision,
    )) {
      _searchResult = candidate;
    }
  }

  void _clearDerivedSearch() {
    final snapRev = ++_snapshotRevision;
    _searchIndex = LocalWorkspaceSearchIndex.empty(snapshotRevision: snapRev);
    _searchResult = LocalSearchResult.empty(
      queryRevision: _queryRevision,
      snapshotRevision: snapRev,
      hasActiveCriteria: _searchQuery.hasActiveCriteria,
    );
  }

  void _applySearchQuery(LocalSearchQuery next) {
    final rev = ++_queryRevision;
    final stamped = next.copyWith(queryRevision: rev);
    final candidate = _searchIndex.evaluate(stamped);
    setState(() {
      _searchQuery = stamped;
      if (shouldApplySearchResult(
        candidate: candidate,
        currentQueryRevision: _queryRevision,
        currentSnapshotRevision: _snapshotRevision,
      )) {
        _searchResult = candidate;
      }
    });
  }

  void _onSearchTextChanged() {
    if (_searchController.text == _lastSearchText) return;
    _lastSearchText = _searchController.text;
    _applySearchQuery(_searchQuery.copyWith(text: _lastSearchText));
  }

  void _clearSearchText() {
    if (_searchController.text.isEmpty) return;
    _lastSearchText = '';
    _searchController.clear();
    _applySearchQuery(_searchQuery.copyWith(text: ''));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && mounted && _searchFieldFocus.context != null) {
        _searchFieldFocus.requestFocus();
      }
    });
  }

  void _resetSearchAndFilters() {
    _lastSearchText = '';
    if (_searchController.text.isNotEmpty) {
      _searchController.clear();
    }
    _applySearchQuery(const LocalSearchQuery());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && mounted && _searchFieldFocus.context != null) {
        _searchFieldFocus.requestFocus();
      }
    });
  }

  void _syncNoteFocusNodes(LocalNotesSnapshot snap) {
    final editableIds = <String>{
      for (final note in snap.visibleNotes)
        if (note.isEditable) note.id,
    };
    final staleIds =
        _noteFocusNodes.keys.where((id) => !editableIds.contains(id)).toList();
    for (final id in staleIds) {
      _noteFocusNodes.remove(id)?.dispose();
    }
    for (final id in editableIds) {
      _noteFocusNodes.putIfAbsent(
        id,
        () => FocusNode(debugLabel: 'c41-note-$id'),
      );
    }
  }

  List<String> _editableNoteIds() => <String>[
        for (final note in _visibleListNotes)
          if (note.isEditable) note.id,
      ];

  FocusNode? _fallbackCreateNode(NoteKind kind) {
    final preferred =
        kind == NoteKind.todo ? _newChecklistButtonFocus : _newTextButtonFocus;
    if (preferred.context != null && preferred.canRequestFocus) {
      return preferred;
    }
    if (_newTextButtonFocus.context != null) return _newTextButtonFocus;
    if (_refreshButtonFocus.context != null) return _refreshButtonFocus;
    return null;
  }

  void _restoreListFocus({
    String? preferredNoteId,
    required NoteKind fallbackKind,
  }) {
    if (_disposed || !mounted) return;
    if (preferredNoteId != null) {
      final editableIds = _editableNoteIds();
      final idx = editableIds.indexOf(preferredNoteId);
      if (idx >= 0) {
        _focusNoteById(preferredNoteId, fallbackKind: fallbackKind);
        return;
      }
    }
    if (_searchQuery.hasActiveCriteria &&
        _searchFieldFocus.context != null &&
        _searchFieldFocus.canRequestFocus) {
      _searchFieldFocus.requestFocus();
      return;
    }
    _fallbackCreateNode(fallbackKind)?.requestFocus();
  }

  void _focusNoteById(
    String id, {
    NoteKind fallbackKind = NoteKind.text,
    int attemptsLeft = 8,
    int? expectedScrollGen,
  }) {
    if (_disposed || !mounted) return;
    final gen = expectedScrollGen ?? ++_scrollGen;
    if (gen != _scrollGen) return;
    final node = _noteFocusNodes[id];
    if (node == null) {
      _fallbackCreateNode(fallbackKind)?.requestFocus();
      return;
    }
    final ctx = node.context;
    if (ctx != null && ctx.mounted) {
      Scrollable.ensureVisible(
        ctx,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
      node.requestFocus();
      return;
    }
    if (attemptsLeft <= 0 || !_listScrollController.hasClients) {
      _fallbackCreateNode(fallbackKind)?.requestFocus();
      return;
    }
    final visible = _visibleListNotes;
    final idx = visible.indexWhere((n) => n.id == id);
    if (idx < 0) {
      _fallbackCreateNode(fallbackKind)?.requestFocus();
      return;
    }
    final pos = _listScrollController.position;
    final count = visible.length;
    final estimated = count <= 1
        ? 0.0
        : (pos.maxScrollExtent * (idx / (count - 1)))
            .clamp(0.0, pos.maxScrollExtent);
    _listScrollController.jumpTo(estimated);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusNoteById(
        id,
        fallbackKind: fallbackKind,
        attemptsLeft: attemptsLeft - 1,
        expectedScrollGen: gen,
      );
    });
  }

  void _moveNoteListFocus(LocalNoteListMove move) {
    final editableIds = _editableNoteIds();
    if (editableIds.isEmpty) return;
    var currentIdx = -1;
    for (var i = 0; i < editableIds.length; i++) {
      if (_noteFocusNodes[editableIds[i]]?.hasFocus == true) {
        currentIdx = i;
        break;
      }
    }
    final int targetIdx = switch (move) {
      LocalNoteListMove.first => 0,
      LocalNoteListMove.last => editableIds.length - 1,
      LocalNoteListMove.next =>
        currentIdx < 0 ? 0 : (currentIdx + 1).clamp(0, editableIds.length - 1),
      LocalNoteListMove.previous => currentIdx < 0
          ? editableIds.length - 1
          : (currentIdx - 1).clamp(0, editableIds.length - 1),
    };
    _focusNoteById(editableIds[targetIdx]);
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
        _syncNoteFocusNodes(snap);
        _rebuildIndexAndSearch(snap);
        _phase = _LoadPhase.ready;
        _errorMessage = null;
      });
    } on LocalStoreException catch (error) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _clearDerivedSearch();
        _phase = _LoadPhase.unavailable;
        _errorMessage = _describeFailure(error.code);
      });
    } catch (_) {
      if (_disposed || opGen != _generation) return;
      setState(() {
        _clearDerivedSearch();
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
      _busyLabel = 'Refreshing local notes…';
      _errorMessage = null;
    });
    try {
      final snap = await store.readSnapshot();
      if (_disposed || opGen != _generation) return;
      setState(() {
        _syncNoteFocusNodes(snap);
        _rebuildIndexAndSearch(snap);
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
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  Future<void> _showShortcutsDialog() async {
    if (_dialogOpen || !mounted) return;
    _dialogOpen = true;
    final useMeta = localWorkspaceUsesMeta(Theme.of(context).platform);
    try {
      await showDialog<void>(
        useRootNavigator: false,
        context: context,
        builder: (dialogContext) {
          final textScale = MediaQuery.textScalerOf(dialogContext).scale(1);
          final stackRows =
              MediaQuery.sizeOf(dialogContext).width < 460 || textScale > 1.3;
          return AlertDialog(
            title: const Text('Keyboard shortcuts'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      useMeta
                          ? 'Showing macOS shortcut labels.'
                          : 'Showing Windows/Linux labels. macOS uses Cmd+Enter to save.',
                      style: AppType.bodySm,
                    ),
                    const SizedBox(height: AppSpace.sm),
                    for (final binding in kLocalWorkspaceShortcuts)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: stackRows
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  MonoLabel(
                                    useMeta ? binding.macKeys : binding.keys,
                                    color: context.colors.textPrimary,
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${binding.scope}: ${binding.action}',
                                    style: AppType.bodySm,
                                  ),
                                ],
                              )
                            : Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  SizedBox(
                                    width: 152,
                                    child: MonoLabel(
                                      useMeta ? binding.macKeys : binding.keys,
                                      color: context.colors.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(width: AppSpace.sm),
                                  Expanded(
                                    child: Text(
                                      '${binding.scope}: ${binding.action}',
                                      style: AppType.bodySm,
                                    ),
                                  ),
                                ],
                              ),
                      ),
                    const SizedBox(height: AppSpace.sm),
                    const Text(
                      'Browser shortcuts (find, tabs, address bar, reload, zoom) and text-editing shortcuts (select, clipboard, undo/redo, carets) remain unchanged. There are no Delete/Backspace shortcuts for removing notes.',
                      style: AppType.bodySm,
                    ),
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              ElevatedButton(
                autofocus: true,
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Close'),
              ),
            ],
          );
        },
      );
    } finally {
      _dialogOpen = false;
      if (!_disposed && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_disposed && mounted) {
            _shortcutsButtonFocus.requestFocus();
          }
        });
      }
    }
  }

  Future<bool> _confirmDiscardIfDirty() async {
    if (_activeEditor == null || !_editorDirty.value) return true;
    if (_dialogOpen) return false;
    _dialogOpen = true;
    bool? discard;
    try {
      discard = await showDialog<bool>(
        useRootNavigator: false,
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Discard unsaved changes?'),
          content: const Text(
            'Your latest edits have not been saved to this browser yet.',
          ),
          actions: <Widget>[
            TextButton(
              autofocus: true,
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
    } finally {
      _dialogOpen = false;
    }
    if (discard != true && !_disposed && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _activeEditor?.editorKey.currentState?.focusAfterDialogCancel();
      });
    }
    return discard == true;
  }

  Future<void> _openCreate(NoteKind kind) async {
    if (_busy || _mediaBusy || _dialogOpen || _phase != _LoadPhase.ready) {
      return;
    }
    if (!await _confirmDiscardIfDirty() || !mounted) return;
    _returnNoteId = null;
    _returnKind = kind;
    _editorDirty.value = false;
    setState(() {
      _browseWhileEditing = false;
      _activeEditor = _EditorSession(draftId: newId(), kind: kind);
      _statusMessage = null;
      _errorMessage = null;
    });
  }

  Future<void> _openEdit(LocalNoteRecord record) async {
    if (_busy || _mediaBusy || _dialogOpen || !record.isEditable) return;
    if (_activeEditor?.original?.id == record.id &&
        _activeEditor?.original?.contentSig == record.contentSig) {
      _activeEditor?.editorKey.currentState?.focusTitle();
      return;
    }
    if (!await _confirmDiscardIfDirty() || !mounted) return;
    _returnNoteId = record.id;
    _returnKind = record.kind;
    _editorDirty.value = false;
    setState(() {
      _browseWhileEditing = false;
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
    if (_busy || _dialogOpen) return;
    if (!force && !await _confirmDiscardIfDirty()) return;
    if (!mounted) return;
    final restoreNoteId = _returnNoteId;
    final restoreKind = _returnKind;
    _mediaBusy = false;
    _editorDirty.value = false;
    setState(() {
      _activeEditor = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restoreListFocus(
        preferredNoteId: restoreNoteId,
        fallbackKind: restoreKind,
      );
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
      _busyLabel = 'Saving note…';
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
                convertedFromTodo: draft.convertedFromTodo,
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
        _syncNoteFocusNodes(updated);
        _rebuildIndexAndSearch(updated);
        _statusMessage = widget.account != null
            ? null
            : saveAsCopy
                ? 'Saved as a copy in this browser.'
                : 'Saved in this browser.';
        if (widget.account == null &&
            savedRecord != null &&
            savedRecord.isEditable) {
          _returnNoteId = savedRecord.id;
          _returnKind = savedRecord.kind;
          _activeEditor = _EditorSession(
            draftId: savedRecord.id,
            kind: savedRecord.kind,
            original: savedRecord,
            initialFocus: _EditorFocusTarget.save,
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
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  Future<void> _reloadNewerForEditor(_EditorSession session) async {
    final store = _store;
    if (store == null || _busy) return;
    final opGen = ++_generation;
    setState(() {
      _busy = true;
      _busyLabel = 'Reloading newer version…';
      _errorMessage = null;
    });
    try {
      final snap = await store.readSnapshot();
      if (_disposed || opGen != _generation) return;
      final fresh =
          session.original == null ? null : snap.byId(session.original!.id);
      _editorDirty.value = false;
      setState(() {
        _syncNoteFocusNodes(snap);
        _rebuildIndexAndSearch(snap);
        if (fresh != null && fresh.isEditable) {
          _returnNoteId = fresh.id;
          _returnKind = fresh.kind;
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
      if (fresh == null || !fresh.isEditable) {
        final fallbackKind = _returnKind;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _restoreListFocus(fallbackKind: fallbackKind);
        });
      }
    } on LocalStoreException catch (error) {
      if (_disposed || opGen != _generation) return;
      setState(() => _errorMessage = _describeFailure(error.code));
    } finally {
      if (!_disposed && opGen == _generation && mounted) {
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  Future<void> _confirmAndDelete(LocalNoteRecord record) async {
    if (_busy || _dialogOpen || !record.isEditable) return;
    _dialogOpen = true;
    bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        useRootNavigator: false,
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Delete note?'),
          content: Text(
            widget.account == null
                ? 'This marks the note as deleted in this browser and removes it from your note list.'
                : 'This moves the note to the bin in this browser. The next sync sends the deletion to your account.',
          ),
          actions: <Widget>[
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: context.colors.dangerText,
                foregroundColor: Theme.of(context).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
    } finally {
      _dialogOpen = false;
    }
    if (confirmed != true) {
      if (!_disposed && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _activeEditor?.editorKey.currentState?.focusDeleteButton();
        });
      }
      return;
    }
    if (!mounted) return;
    final priorIds = _editableNoteIds();
    final priorIdx = priorIds.indexOf(record.id);
    String? neighborId;
    if (priorIdx >= 0) {
      if (priorIdx + 1 < priorIds.length) {
        neighborId = priorIds[priorIdx + 1];
      } else if (priorIdx - 1 >= 0) {
        neighborId = priorIds[priorIdx - 1];
      }
    }
    final store = _store;
    if (store == null) return;
    final opGen = ++_generation;
    setState(() {
      _busy = true;
      _busyLabel = 'Deleting note…';
      _errorMessage = null;
      _statusMessage = 'Deleting from this browser...';
    });
    try {
      final updated = await store.deleteNote(expected: record);
      if (_disposed || opGen != _generation) return;
      _editorDirty.value = false;
      final closedActive = _activeEditor?.original?.id == record.id;
      setState(() {
        _syncNoteFocusNodes(updated);
        _rebuildIndexAndSearch(updated);
        if (closedActive) {
          _activeEditor = null;
        }
        _statusMessage = 'Deleted in this browser.';
      });
      if (closedActive) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _restoreListFocus(
            preferredNoteId: neighborId,
            fallbackKind: record.kind,
          );
        });
      }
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
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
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

  Widget _buildHeaderChrome({
    required bool showBack,
    required double availableWidth,
    required bool compactHeight,
  }) {
    final busyLabel = _busyLabel ?? 'Syncing local storage operation';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _buildHeader(
          showBack: showBack,
          availableWidth: availableWidth,
          compactHeight: compactHeight,
        ),
        if (showBack) const HairRule(),
        if (_busy) _buildLocalBusyIndicator(context, busyLabel),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= _wideBreakpoint;
        final showEditor = _activeEditor != null;
        return PopScope(
          canPop: !showEditor,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && showEditor) {
              _closeEditor();
            }
          },
          child: Scaffold(
            backgroundColor: context.colors.canvas,
            body: SafeArea(
              child: LayoutBuilder(
                builder: (context, bodyConstraints) {
                  final compactHeight = bodyConstraints.maxHeight < 220 ||
                      (textScale > 1.25 &&
                          bodyConstraints.maxHeight < 200 * textScale);
                  final headerChrome = _buildHeaderChrome(
                    showBack: showEditor,
                    availableWidth: bodyConstraints.maxWidth,
                    compactHeight: compactHeight,
                  );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      headerChrome,
                      Expanded(
                        child: switch (_phase) {
                          _LoadPhase.loading => _buildLoading(),
                          _LoadPhase.unavailable => _buildUnavailable(),
                          _LoadPhase.ready => !showEditor
                              ? Center(
                                  child: ConstrainedBox(
                                      constraints:
                                          const BoxConstraints(maxWidth: 1480),
                                      child: _buildListPane()))
                              : isWide && _browseWhileEditing
                                  ? _buildWideBody(
                                      availableHeight:
                                          bodyConstraints.maxHeight,
                                      compactHeight: compactHeight,
                                    )
                                  : Column(children: [
                                      if (!compactHeight) _buildStatusBanner(),
                                      Expanded(
                                          child: _buildEditorPane(
                                        _activeEditor!,
                                        availableHeight:
                                            bodyConstraints.maxHeight,
                                        compactHeight: compactHeight,
                                      ))
                                    ]),
                        },
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader({
    required bool showBack,
    required double availableWidth,
    required bool compactHeight,
  }) {
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final compact = compactHeight ||
        availableWidth < 480 ||
        (textScale > 1.25 && availableWidth < 360 * textScale);
    final stackActions =
        !compact && (availableWidth < 660 || availableWidth < 450 * textScale);
    final actions = _phase != _LoadPhase.ready
        ? const <Widget>[]
        : <Widget>[
            if (showBack && availableWidth >= _wideBreakpoint && !compactHeight)
              IconButton(
                tooltip: _browseWhileEditing ? 'Focus editor' : 'Browse notes',
                onPressed: () =>
                    setState(() => _browseWhileEditing = !_browseWhileEditing),
                icon: Icon(_browseWhileEditing
                    ? Icons.fullscreen
                    : Icons.grid_view_rounded),
              ),
            if (widget.account == null || !compact)
              compact
                  ? MergeSemantics(
                      child: Semantics(
                        label: 'Keyboard shortcuts',
                        child: Tooltip(
                          message: 'Keyboard shortcuts',
                          excludeFromSemantics: true,
                          child: IconButton(
                            focusNode: _shortcutsButtonFocus,
                            onPressed: _showShortcutsDialog,
                            icon: const Icon(Icons.keyboard_outlined),
                          ),
                        ),
                      ),
                    )
                  : OutlinedButton.icon(
                      focusNode: _shortcutsButtonFocus,
                      onPressed: _showShortcutsDialog,
                      icon: const Icon(Icons.keyboard_outlined, size: 16),
                      label: const Text('Shortcuts'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpace.md,
                          vertical: AppSpace.sm,
                        ),
                      ),
                    ),
            if (widget.account != null)
              ...widget.account!
                  .actions(_activeEditor != null || _busy || _mediaBusy)
            else
              compact
                  ? MergeSemantics(
                      child: Semantics(
                        label: 'Refresh notes',
                        child: Tooltip(
                          message: 'Refresh notes',
                          excludeFromSemantics: true,
                          child: IconButton(
                            focusNode: _refreshButtonFocus,
                            onPressed: _busy ? null : _refresh,
                            icon: const Icon(AtomicIcons.refresh),
                          ),
                        ),
                      ),
                    )
                  : OutlinedButton.icon(
                      focusNode: _refreshButtonFocus,
                      onPressed: _busy ? null : _refresh,
                      icon: const Icon(AtomicIcons.refresh, size: 16),
                      label: const Text('Refresh'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpace.md,
                          vertical: AppSpace.sm,
                        ),
                      ),
                    ),
            if (widget.account == null && !(compact && showBack))
              const AppearanceButton(),
          ];
    final heading = EditorialWorkspaceTitle(
      section: '',
      title: widget.account == null ? 'Offline workspace' : 'Notes',
      compact: compact,
    );
    final titleRow = Row(
      children: <Widget>[
        if (showBack) ...<Widget>[
          MergeSemantics(
            child: Semantics(
              label: 'Back to notes',
              child: Tooltip(
                message: 'Back to notes',
                excludeFromSemantics: true,
                child: IconButton(
                  onPressed: _busy ? null : () => _closeEditor(),
                  icon: const Icon(Icons.arrow_back),
                ),
              ),
            ),
          ),
          const SizedBox(width: AppSpace.xs),
        ],
        Expanded(child: heading),
        if (!stackActions && actions.isNotEmpty) ...<Widget>[
          const SizedBox(width: AppSpace.xs),
          Wrap(
            spacing: AppSpace.xs,
            runSpacing: AppSpace.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: actions,
          ),
        ],
      ],
    );
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: availableWidth >= 900
            ? math.max(40.0, (availableWidth - 1400) / 2)
            : AppSpace.md,
        vertical: compactHeight ? AppSpace.xs : AppSpace.sm + 4,
      ),
      child: stackActions && actions.isNotEmpty
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                titleRow,
                const SizedBox(height: AppSpace.sm),
                Wrap(
                  spacing: AppSpace.xs,
                  runSpacing: AppSpace.xs,
                  alignment: WrapAlignment.end,
                  children: actions,
                ),
              ],
            )
          : titleRow,
    );
  }

  Widget _buildLocalNotice() {
    const scope = Wrap(spacing: 4, runSpacing: 4, children: [
      DataChip('Local only', active: true),
      DataChip('Cloud sync unavailable'),
    ]);
    const warning = Text(
        'Notes are saved in this browser’s site data only. Clearing browser data removes local notes. Google sign-in and Drive sync are unavailable in this mode.',
        style: AppType.bodySm);
    return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: LayoutBuilder(builder: (context, bounds) {
          final wide =
              bounds.maxWidth > 860 * MediaQuery.textScalerOf(context).scale(1);
          if (wide) {
            return const Row(children: [
              scope,
              SizedBox(width: 16),
              Expanded(child: warning)
            ]);
          }
          return const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [scope, SizedBox(height: 8), warning]);
        }));
  }

  Widget _buildStatusBanner() {
    final error = _errorMessage;
    final status = _statusMessage;
    if (error == null && status == null) return const SizedBox.shrink();
    final isError = error != null;
    final message = isError ? error : status!;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpace.sm),
      child: EditorialModule(
        padding: const EdgeInsets.all(AppSpace.sm + 4),
        fill: isError
            ? Theme.of(context).colorScheme.errorContainer
            : context.colors.surface,
        accent: !isError,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              isError ? Icons.error_outline : Icons.check_circle_outline,
              size: 18,
              color: isError
                  ? Theme.of(context).colorScheme.onErrorContainer
                  : context.colors.accentText,
            ),
            const SizedBox(width: AppSpace.sm),
            Expanded(
              child: Semantics(
                key: ValueKey<String>(isError ? 'err:$message' : 'ok:$message'),
                liveRegion: true,
                child: Text(
                  message,
                  style: AppType.bodySm.copyWith(
                    color: isError
                        ? Theme.of(context).colorScheme.onErrorContainer
                        : context.colors.textPrimary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoading() {
    return Builder(
      builder: (context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpace.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (!MediaQuery.disableAnimationsOf(context)) ...<Widget>[
                const CircularProgressIndicator(
                  semanticsLabel: 'Loading local notes',
                ),
                const SizedBox(height: AppSpace.md),
              ],
              Semantics(
                liveRegion: true,
                child:
                    const Text('Loading local notes...', style: AppType.bodyMd),
              ),
            ],
          ),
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
            fill: context.colors.surface,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                MonoLabel('STORAGE UNAVAILABLE',
                    color: context.colors.dangerText),
                const SizedBox(height: AppSpace.sm),
                Text(
                  _errorMessage ?? 'Local storage could not be opened.',
                  style: AppType.bodyMd,
                ),
                const SizedBox(height: AppSpace.md),
                ElevatedButton.icon(
                  onPressed: _loadWorkspace,
                  icon: const Icon(AtomicIcons.refresh, size: 18),
                  label: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWideBody({
    double? availableHeight,
    bool compactHeight = false,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(
          width: (MediaQuery.sizeOf(context).width * .33).clamp(360.0, 480.0),
          child: FocusTraversalGroup(child: _buildListPane(compact: true)),
        ),
        Container(width: AppStroke.rule, color: context.colors.outline),
        Expanded(
          child: FocusTraversalGroup(
            child: _buildEditorPane(_activeEditor!,
                availableHeight: availableHeight, compactHeight: compactHeight),
          ),
        ),
      ],
    );
  }

  Widget _welcome(int count, Widget create, {required bool compact}) {
    final c = context.colors;
    final synced = widget.account?.syncSummary;
    final hour = DateTime.now().hour;
    final greeting = hour < 12
        ? 'Good morning'
        : hour < 17
            ? 'Good afternoon'
            : 'Good evening';
    return LayoutBuilder(builder: (context, bounds) {
      final scale = MediaQuery.textScalerOf(context).scale(1);
      final roomy = bounds.maxWidth >= 700 * scale && !compact;
      final summary = Row(children: [
        if (bounds.maxWidth >= 265 && scale <= 1.5) ...[
          MascotStage(size: roomy ? 72 : 56),
          const SizedBox(width: 16)
        ],
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(greeting,
              style: roomy ? AppType.headlineSm : AppType.bodyMedium15),
          const SizedBox(height: 3),
          Wrap(
              spacing: 10,
              runSpacing: 3,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(count == 1 ? '1 note' : '$count notes',
                    style: AppType.bodyMd.copyWith(color: c.textSecondary)),
                if (synced != null)
                  Semantics(
                      liveRegion: true,
                      child: Text(synced,
                          style:
                              AppType.bodySm.copyWith(color: c.textSecondary))),
              ]),
        ])),
      ]);
      if (compact || scale > 1.5 || MediaQuery.sizeOf(context).height < 480) {
        return Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              create,
              if (synced != null)
                Semantics(
                    liveRegion: true,
                    child: Text(synced, style: AppType.bodySm))
            ]);
      }
      return DecoratedBox(
          decoration:
              BoxDecoration(borderRadius: AppRadius.lg, color: c.surface),
          child: Padding(
              padding: EdgeInsets.all(roomy ? 20 : 14),
              child: roomy ||
                      (widget.account != null &&
                          bounds.maxWidth >= 310 &&
                          scale <= 1.2)
                  ? Row(children: [
                      Expanded(child: summary),
                      const SizedBox(width: 8),
                      create
                    ])
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                          summary,
                          const SizedBox(height: 12),
                          create
                        ])));
    });
  }

  Widget _buildSearchAndFilters() {
    final activeFilter = _searchQuery.filter;
    final hasText = _searchController.text.isNotEmpty;
    final search = TextField(
      focusNode: _searchFieldFocus,
      controller: _searchController,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        labelText: 'Search notes',
        enabledBorder: const OutlineInputBorder(
            borderRadius: AppRadius.chip, borderSide: BorderSide.none),
        focusedBorder: OutlineInputBorder(
            borderRadius: AppRadius.chip,
            borderSide: BorderSide(color: context.colors.accentText, width: 2)),
        hintText: 'Title, text, checklist, or #tag',
        isDense: true,
        prefixIcon: const Icon(AtomicIcons.search, size: 18),
        suffixIcon: hasText
            ? IconButton(
                tooltip: 'Clear search',
                onPressed: _clearSearchText,
                icon: const Icon(AtomicIcons.x, size: 18),
              )
            : null,
      ),
    );
    final filters = Wrap(
      spacing: AppSpace.xs,
      runSpacing: AppSpace.xs,
      children: <Widget>[
        _buildTypeChip('All', LocalNoteFilter.all, activeFilter),
        _buildTypeChip('Notes', LocalNoteFilter.notes, activeFilter),
        _buildTypeChip('To-dos', LocalNoteFilter.todos, activeFilter),
        Semantics(
            expanded: _filtersExpanded,
            child: IconButton(
              tooltip: 'Filter notes',
              isSelected: _searchQuery.pinnedOnly || _searchQuery.importantOnly,
              selectedIcon: Icon(AtomicIcons.adjustmentsHorizontal,
                  color: context.colors.accentText),
              icon: const Icon(AtomicIcons.adjustmentsHorizontal),
              onPressed: () =>
                  setState(() => _filtersExpanded = !_filtersExpanded),
            )),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(builder: (context, bounds) {
          final scale = MediaQuery.textScalerOf(context).scale(1);
          if (bounds.maxWidth >= 740 * scale) {
            return Row(children: [
              Expanded(
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 540),
                      child: search)),
              const SizedBox(width: 24),
              filters
            ]);
          }
          return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [search, const SizedBox(height: 8), filters]);
        }),
        if (_filtersExpanded)
          Wrap(
            spacing: AppSpace.xs,
            children: [
              _buildFlagChip(
                'Pinned',
                selected: _searchQuery.pinnedOnly,
                onSelected: (value) => _applySearchQuery(
                  _searchQuery.copyWith(pinnedOnly: value),
                ),
              ),
              _buildFlagChip(
                'Important',
                selected: _searchQuery.importantOnly,
                onSelected: (value) => _applySearchQuery(
                  _searchQuery.copyWith(importantOnly: value),
                ),
              ),
            ],
          ),
      ],
    );
  }

  Widget _buildTypeChip(
    String label,
    LocalNoteFilter value,
    LocalNoteFilter active,
  ) {
    final selected = value == active;
    return _ChipFocusRing(
      active: selected,
      ringColor: context.colors.accentText,
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        showCheckmark: false,
        checkmarkColor: context.colors.onInverse,
        materialTapTargetSize: MaterialTapTargetSize.padded,
        selectedColor: context.colors.textPrimary,
        backgroundColor: context.colors.surface,
        labelStyle: AppType.label.copyWith(
          color:
              selected ? context.colors.onInverse : context.colors.textPrimary,
        ),
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color:
                  selected ? context.colors.canvas : context.colors.accentText,
              width: selected ? 2.0 : 2.5,
            );
          }
          return BorderSide(
            color:
                selected ? context.colors.textPrimary : context.colors.outline,
            width: selected ? AppStroke.hairline : AppStroke.rule,
          );
        }),
        onSelected: (isSelected) {
          if (isSelected && value != active) {
            _applySearchQuery(_searchQuery.copyWith(filter: value));
          }
        },
      ),
    );
  }

  Widget _buildFlagChip(
    String label, {
    required bool selected,
    required ValueChanged<bool> onSelected,
  }) {
    return _ChipFocusRing(
      active: selected,
      ringColor: context.colors.textPrimary,
      child: FilterChip(
        label: Text(label),
        selected: selected,
        showCheckmark: true,
        checkmarkColor: context.colors.onInverse,
        materialTapTargetSize: MaterialTapTargetSize.padded,
        selectedColor: context.colors.inverseSurface,
        backgroundColor: context.colors.surface,
        labelStyle: AppType.label.copyWith(
          color:
              selected ? context.colors.onInverse : context.colors.textPrimary,
        ),
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color:
                  selected ? context.colors.canvas : context.colors.accentText,
              width: selected ? 2.0 : 2.5,
            );
          }
          return BorderSide(
            color: selected
                ? context.colors.accentText
                : context.colors.outlineStrong,
            width: selected ? AppStroke.hairline : AppStroke.rule,
          );
        }),
        onSelected: onSelected,
      ),
    );
  }

  Widget _buildListPane({bool compact = false}) {
    final width =
        compact ? 360.0 : math.min(1480.0, MediaQuery.sizeOf(context).width);
    final inset = width >= 900 ? 40.0 : 16.0;
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final columns = compact
        ? 1
        : ((width - 2 * inset + 12) /
                ((width < 680 ? 164 : 270) * scale.clamp(1, 2)))
            .floor()
            .clamp(1, 5);
    final gap = width >= 900 ? 18.0 : 12.0;
    final quickCreate = !compact && width >= 360 && width < 740 && scale <= 1.2;
    final visible = _visibleListNotes;
    final filtered = _searchResult.hasActiveCriteria;
    return Shortcuts(
      shortcuts: buildLocalNoteListShortcuts(),
      child: Actions(
        actions: <Type, Action<Intent>>{
          MoveLocalNoteFocusIntent: _ScopedListMoveAction(
            isEnabledCheck: () =>
                !_searchFieldFocus.hasFocus && _editableNoteIds().isNotEmpty,
            onMove: _moveNoteListFocus,
          ),
        },
        child: CustomScrollView(
          key: const PageStorageKey('notes-grid'),
          controller: _listScrollController,
          slivers: <Widget>[
            SliverPadding(
              padding: EdgeInsets.fromLTRB(inset, 0, inset, 12),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    widget.account?.notice ?? _buildLocalNotice(),
                    _buildStatusBanner(),
                    const SizedBox(height: AppSpace.sm),
                    _welcome(
                        _searchIndex
                            .evaluate(const LocalSearchQuery())
                            .items
                            .length,
                        widget.account != null
                            ? MenuAnchor(
                                builder: (context, controller, _) => quickCreate
                                    ? IconButton.filled(
                                        focusNode: _newTextButtonFocus,
                                        style: IconButton.styleFrom(
                                            backgroundColor:
                                                context.colors.accent,
                                            foregroundColor:
                                                AtomicPalette.black,
                                            minimumSize: const Size(56, 56)),
                                        tooltip: 'New note',
                                        icon: const Icon(AtomicIcons.plus,
                                            size: 28),
                                        onPressed: _busy
                                            ? null
                                            : () => controller.isOpen
                                                ? controller.close()
                                                : controller.open(),
                                      )
                                    : FilledButton.icon(
                                        focusNode: _newTextButtonFocus,
                                        onPressed: _busy
                                            ? null
                                            : () => controller.isOpen
                                                ? controller.close()
                                                : controller.open(),
                                        icon: const Icon(AtomicIcons.plus),
                                        label: const Text('New note')),
                                menuChildren: [
                                    MenuItemButton(
                                        onPressed: () =>
                                            _openCreate(NoteKind.text),
                                        leadingIcon:
                                            const Icon(AtomicIcons.notes),
                                        child: const Text('Text note')),
                                    MenuItemButton(
                                        onPressed: () =>
                                            _openCreate(NoteKind.todo),
                                        leadingIcon:
                                            const Icon(AtomicIcons.checklist),
                                        child: const Text('Checklist')),
                                  ])
                            : Wrap(
                                spacing: AppSpace.sm,
                                runSpacing: AppSpace.sm,
                                children: <Widget>[
                                  ElevatedButton.icon(
                                    focusNode: _newTextButtonFocus,
                                    onPressed: _busy
                                        ? null
                                        : () => _openCreate(NoteKind.text),
                                    icon:
                                        const Icon(AtomicIcons.plus, size: 18),
                                    label: const Text('Text note'),
                                  ),
                                  OutlinedButton.icon(
                                    focusNode: _newChecklistButtonFocus,
                                    onPressed: _busy
                                        ? null
                                        : () => _openCreate(NoteKind.todo),
                                    icon: const Icon(AtomicIcons.checklist,
                                        size: 18),
                                    label: const Text('Checklist'),
                                  ),
                                ],
                              ),
                        compact: compact),
                    const SizedBox(height: AppSpace.sm),
                    _buildSearchAndFilters(),
                    if (widget.account == null || filtered) ...[
                      const SizedBox(height: AppSpace.sm),
                      SectionHeader(
                        filtered
                            ? 'Results (${visible.length})'
                            : 'Notes (${visible.length})',
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (visible.isEmpty)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpace.md,
                  AppSpace.xs,
                  AppSpace.md,
                  AppSpace.lg,
                ),
                sliver: SliverToBoxAdapter(
                  child: filtered
                      ? EditorialModule(
                          fill: context.colors.surface,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              const MonoLabel('NO MATCHES'),
                              const SizedBox(height: AppSpace.xs),
                              Semantics(
                                liveRegion: true,
                                child: const Text(
                                  'No matching notes.',
                                  style: AppType.bodyMedium15,
                                ),
                              ),
                              const SizedBox(height: AppSpace.xs),
                              const Text(
                                'Try a different search term or reset your active filters.',
                                style: AppType.bodySm,
                              ),
                              const SizedBox(height: AppSpace.sm),
                              OutlinedButton(
                                onPressed: _resetSearchAndFilters,
                                child: const Text('Reset search and filters'),
                              ),
                            ],
                          ),
                        )
                      : widget.account != null
                          ? const EditorialModule(
                              child: Text(
                                  'No notes in this browser. Use Sync to load your cloud notes.'))
                          : const EditorialModule(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  MonoLabel('EMPTY'),
                                  SizedBox(height: AppSpace.xs),
                                  Text('No local notes yet.',
                                      style: AppType.bodyMedium15),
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
                padding: EdgeInsets.fromLTRB(inset, 0, inset, 32),
                sliver: SliverList.separated(
                  itemCount: (visible.length + columns - 1) ~/ columns,
                  separatorBuilder: (_, __) => SizedBox(height: gap),
                  itemBuilder: (context, row) => Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (int col = 0; col < columns; col++) ...[
                          if (col != 0) SizedBox(width: gap),
                          Expanded(
                              child: row * columns + col < visible.length
                                  ? _buildNoteCard(visible[row * columns + col],
                                      selected: _activeEditor?.original?.id ==
                                          visible[row * columns + col].id)
                                  : const SizedBox.shrink()),
                        ],
                      ]),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildNoteCard(LocalNoteRecord record, {required bool selected}) {
    if (record.locked) {
      return ExcludeFocus(
        child: Semantics(
          label: widget.account == null
              ? 'Locked note. Protected on this device. Unavailable in local mode.'
              : 'Locked note. Open in the mobile app.',
          child: EditorialModule(
            padding: const EdgeInsets.all(AppSpace.sm + 4),
            fill: context.colors.surfaceRaised,
            child: Row(
              children: <Widget>[
                Icon(AtomicIcons.lock,
                    size: 18, color: context.colors.textSecondary),
                const SizedBox(width: AppSpace.sm),
                const Expanded(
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
        ),
      );
    }

    if (record.unsupported) {
      return ExcludeFocus(
        child: Semantics(
          label: widget.account == null
              ? 'Unsupported note format. Read only in local mode.'
              : 'Unsupported note format. Read only.',
          child: EditorialModule(
            padding: const EdgeInsets.all(AppSpace.sm + 4),
            fill: context.colors.surfaceRaised,
            child: const Column(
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
        ),
      );
    }

    final displayTitle =
        record.title.trim().isEmpty ? 'Untitled' : record.title.trim();
    final projection = _searchIndex.projectionFor(record);
    final kindLabel = projection?.cardTypeLabel ??
        (record.kind == NoteKind.todo ? 'Checklist' : 'Text');
    final imageCount = projection?.imageCount ?? 0;
    final subtitle = projection?.preview ??
        (record.kind == NoteKind.todo
            ? '${record.doneCount}/${record.items.length} done'
            : record.preview);
    final focusNode = _noteFocusNodes.putIfAbsent(
      record.id,
      () => FocusNode(debugLabel: 'c41-note-${record.id}'),
    );

    return _LocalNoteCard(
      record: record,
      displayTitle: displayTitle,
      kindLabel: kindLabel,
      imageCount: imageCount,
      subtitle: subtitle,
      selected: selected,
      pending: widget.account?.pending.contains(record.id) ?? false,
      focusNode: focusNode,
      onTap: _busy ? null : () => _openEdit(record),
    );
  }

  Widget _buildEditorPane(
    _EditorSession session, {
    double? availableHeight,
    bool compactHeight = false,
  }) {
    return _LocalNoteEditor(
      key: session.editorKey,
      signedIn: widget.account != null,
      session: session,
      busy: _busy,
      availableHeight: availableHeight,
      compactHeight: compactHeight,
      isDialogOpen: () => _dialogOpen,
      setDialogOpen: (open) => _dialogOpen = open,
      onMediaBusyChanged: (busy) {
        if (!_disposed && mounted && _mediaBusy != busy) {
          setState(() => _mediaBusy = busy);
        }
      },
      imageAdapter: widget.imageAdapter,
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

class _ScopedListMoveAction extends Action<MoveLocalNoteFocusIntent> {
  _ScopedListMoveAction({
    required this.isEnabledCheck,
    required this.onMove,
  });

  final bool Function() isEnabledCheck;
  final ValueChanged<LocalNoteListMove> onMove;

  @override
  bool isEnabled(MoveLocalNoteFocusIntent intent) => isEnabledCheck();

  @override
  Object? invoke(MoveLocalNoteFocusIntent intent) {
    onMove(intent.move);
    return null;
  }
}

class _LocalNoteCard extends StatefulWidget {
  final bool pending;
  const _LocalNoteCard({
    required this.pending,
    required this.record,
    required this.displayTitle,
    required this.kindLabel,
    required this.imageCount,
    required this.subtitle,
    required this.selected,
    required this.focusNode,
    required this.onTap,
  });

  final LocalNoteRecord record;
  final String displayTitle;
  final String kindLabel;
  final int imageCount;
  final String subtitle;
  final bool selected;
  final FocusNode focusNode;
  final VoidCallback? onTap;

  @override
  State<_LocalNoteCard> createState() => _LocalNoteCardState();
}

class _LocalNoteCardState extends State<_LocalNoteCard> {
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focused = widget.focusNode.hasFocus;
    widget.focusNode.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(covariant _LocalNoteCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      _focused = widget.focusNode.hasFocus;
      widget.focusNode.addListener(_onFocusChange);
    }
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_onFocusChange);
    super.dispose();
  }

  void _onFocusChange() {
    if (mounted && _focused != widget.focusNode.hasFocus) {
      setState(() => _focused = widget.focusNode.hasFocus);
    }
  }

  @override
  Widget build(BuildContext context) {
    final highlighted = widget.selected || _focused;
    final c = context.colors;
    final important = widget.record.important;
    final date = DateTime.tryParse(widget.record.updatedAt)?.toLocal();
    final stamp = date == null
        ? ''
        : MaterialLocalizations.of(context).formatShortDate(date);
    final titleColor = important ? c.importantTitle : c.textPrimary;
    final detail = important ? c.onInverse : c.textSecondary;
    // Rich and task-line documents use items for format metadata.
    final checks = widget.record.kind == NoteKind.todo
        ? widget.record.items
        : const <LocalTodoItem>[];
    final compact = MediaQuery.sizeOf(context).width < 600;

    return Semantics(
      selected: widget.selected,
      child: Material(
        animationDuration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : kThemeAnimationDuration,
        color: important ? c.inverseSurface : c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.std,
          side: BorderSide(
            color: highlighted
                ? (important ? c.accent : c.accentText)
                : Colors.transparent,
            width: highlighted ? AppStroke.offset : AppStroke.rule,
          ),
        ),
        child: InkWell(
          focusNode: widget.focusNode,
          borderRadius: AppRadius.std,
          focusColor: context.colors.accentText.withValues(alpha: 0.14),
          onTap: widget.onTap,
          child: Padding(
            padding: EdgeInsets.all(compact ? 16 : 22),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.displayTitle,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.bodyMedium15.copyWith(
                      fontSize: compact ? 17 : 21, color: titleColor)),
              if (widget.subtitle.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(widget.subtitle,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.bodyMd.copyWith(color: detail)),
              ],
              for (final item in checks.take(3))
                Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Row(children: [
                      Icon(
                          item.done
                              ? Icons.check_box_rounded
                              : Icons.check_box_outline_blank_rounded,
                          color: detail,
                          size: 16,
                          semanticLabel: item.done ? 'Completed' : 'Open'),
                      const SizedBox(width: 6),
                      Expanded(
                          child: Text(item.text,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.bodySm.copyWith(
                                  color: detail,
                                  decoration: item.done
                                      ? TextDecoration.lineThrough
                                      : TextDecoration.none))),
                    ])),
              if (widget.pending)
                Text('Changes pending',
                    style: AppType.label.copyWith(
                        color: important ? c.onInverse : c.accentText)),
              const SizedBox(height: 20),
              Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (widget.record.pinned)
                      Icon(AtomicIcons.pin,
                          size: 16, semanticLabel: 'Pinned', color: titleColor),
                    if (important)
                      Icon(AtomicIcons.starFilled,
                          size: 16,
                          semanticLabel: 'Important',
                          color: c.isDark ? AtomicPalette.orange700 : c.accent),
                    if (stamp.isNotEmpty)
                      Text(stamp,
                          style: AppType.bodySm.copyWith(color: detail)),
                    if (widget.kindLabel != 'Text' && checks.isEmpty)
                      Text(widget.kindLabel.toUpperCase(),
                          style: AppType.labelMonoSm.copyWith(color: detail)),
                    if (widget.imageCount > 0)
                      DataChip(widget.imageCount == 1
                          ? '1 img'
                          : '${widget.imageCount} imgs')
                  ]),
            ]),
          ),
        ),
      ),
    );
  }
}

class _EditorBlock {
  _EditorBlock.text({
    required String text,
    List<LocalStyleRun> styles = const <LocalStyleRun>[],
    required this.isChecklist,
    this.done = false,
  })  : imageBase64 = null,
        lastText = text,
        lastStyles = styles,
        hadNewline = text.contains('\n'),
        controller = LocalRichNoteController(text: text, styles: styles),
        focusNode = FocusNode(debugLabel: 'c43-block-text'),
        viewButtonFocus = null;

  _EditorBlock.image({required String base64})
      : imageBase64 = base64,
        isChecklist = false,
        done = false,
        lastText = '',
        lastStyles = const <LocalStyleRun>[],
        hadNewline = false,
        controller = null,
        focusNode = null,
        viewButtonFocus = FocusNode(debugLabel: 'c43-block-image-view');

  final String? imageBase64;
  bool isChecklist;
  bool done;
  String lastText;
  List<LocalStyleRun> lastStyles;
  bool hadNewline;
  final LocalRichNoteController? controller;
  final FocusNode? focusNode;
  final FocusNode? viewButtonFocus;

  bool get isImage => imageBase64 != null;

  void dispose() {
    controller?.dispose();
    focusNode?.dispose();
    viewButtonFocus?.dispose();
  }
}

class _LocalNoteEditor extends StatefulWidget {
  final bool signedIn;
  const _LocalNoteEditor({
    required this.signedIn,
    required this.session,
    required this.busy,
    this.availableHeight,
    this.compactHeight = false,
    required this.isDialogOpen,
    required this.setDialogOpen,
    required this.onMediaBusyChanged,
    required this.dirtyNotifier,
    required this.describeFailure,
    required this.onSave,
    required this.onDelete,
    required this.onCancel,
    required this.onReloadNewer,
    this.imageAdapter,
    super.key,
  });

  final _EditorSession session;
  final bool busy;
  final double? availableHeight;
  final bool compactHeight;
  final bool Function() isDialogOpen;
  final ValueChanged<bool> setDialogOpen;
  final ValueChanged<bool> onMediaBusyChanged;
  final LocalEditorImageAdapter? imageAdapter;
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
  final GlobalKey _editorContentKey = GlobalKey(debugLabel: 'c45-editor-body');
  final TextEditingController _tagInput = TextEditingController();
  late final LocalNoteDocument _doc = widget.session.original == null
      ? LocalNoteDocument.empty(
          initialKind: widget.session.kind,
          graphemeCounter: countLocalGraphemes,
        )
      : LocalNoteDocument.fromRecord(
          widget.session.original!,
          graphemeCounter: countLocalGraphemes,
        );
  late final LocalNoteWordLimit _wordLimit = LocalNoteWordLimit(
    originalWords: widget.session.original == null
        ? 0
        : LocalNoteWordLimit.count(
            title: widget.session.original!.title,
            lines: _doc.lines,
          ),
  );
  late final List<_EditorBlock> _blocks = <_EditorBlock>[];
  final Map<String, Uint8List> _imageBytesCache = <String, Uint8List>{};
  final Map<String, ImageProvider> _imageThumbProviders =
      <String, ImageProvider>{};
  final ValueNotifier<int> _wordCountNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _activeToolbarFlags = ValueNotifier<int>(0);
  late final LocalEditorImageAdapter _imageAdapter =
      widget.imageAdapter ?? createLocalEditorImageAdapter();
  void Function()? _disposePasteListener;

  late bool _pinned = widget.session.original?.pinned ?? false;
  late bool _important = widget.session.original?.important ?? false;
  late String _lastTitle = _title.text;
  String _lastTagInput = '';
  int _activeBlockIndex = -1;
  int _wordCount = 0;
  int _mediaGen = 0;
  bool _saving = false;
  bool _mediaBusy = false;
  String? _error;
  String? _tagError;
  String? _mediaStatus;
  bool _isConflict = false;
  double? _lastInsetBottom;
  double? _lastTextScale;
  Size? _lastViewSize;
  bool _caretCheckScheduled = false;

  final FocusNode _editorScopeFocus = FocusNode(debugLabel: 'c43-editor-scope');
  final FocusNode _titleFocus = FocusNode(debugLabel: 'c41-editor-title');
  final FocusNode _tagInputFocus = FocusNode(debugLabel: 'c43-editor-tag');
  final FocusNode _deleteButtonFocus =
      FocusNode(debugLabel: 'c41-editor-delete');
  final FocusNode _saveButtonFocus = FocusNode(debugLabel: 'c41-editor-save');
  final FocusNode _reloadNewerFocus =
      FocusNode(debugLabel: 'c41-editor-reload-newer');
  final FocusNode _saveAsCopyFocus =
      FocusNode(debugLabel: 'c41-editor-save-copy');
  final FocusNode _addImageButtonFocus =
      FocusNode(debugLabel: 'c43-editor-add-image');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final insetBottom = MediaQuery.viewInsetsOf(context).bottom;
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final viewSize = MediaQuery.sizeOf(context);
    if (_lastInsetBottom != null &&
        (_lastInsetBottom != insetBottom ||
            _lastTextScale != textScale ||
            _lastViewSize != viewSize)) {
      _scheduleCaretVisibilityCheck();
    }
    _lastInsetBottom = insetBottom;
    _lastTextScale = textScale;
    _lastViewSize = viewSize;
  }

  @override
  void didUpdateWidget(covariant _LocalNoteEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.availableHeight != widget.availableHeight ||
        oldWidget.compactHeight != widget.compactHeight) {
      _scheduleCaretVisibilityCheck();
    }
  }

  void _scheduleCaretVisibilityCheck() {
    if (_caretCheckScheduled || !mounted || widget.isDialogOpen()) return;
    _caretCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _caretCheckScheduled = false;
      _ensureActiveCaretVisible();
    });
  }

  FocusNode? _findFocusedEditableNode() {
    if (_titleFocus.hasPrimaryFocus) return _titleFocus;
    if (_tagInputFocus.hasPrimaryFocus) return _tagInputFocus;
    for (final block in _blocks) {
      final node = block.focusNode;
      if (node != null && node.hasPrimaryFocus) return node;
    }
    return null;
  }

  EditableTextState? _findEditableTextState(BuildContext root) {
    final ancestor = root.findAncestorStateOfType<EditableTextState>();
    if (ancestor != null) return ancestor;
    EditableTextState? hit;
    void visit(Element element) {
      if (hit != null) return;
      if (element is StatefulElement && element.state is EditableTextState) {
        hit = element.state as EditableTextState;
        return;
      }
      element.visitChildren(visit);
    }

    root.visitChildElements(visit);
    return hit;
  }

  void _ensureActiveCaretVisible() {
    if (!mounted || widget.isDialogOpen()) return;
    final focused = _findFocusedEditableNode();
    if (focused == null || !focused.hasPrimaryFocus) return;
    final ctx = focused.context;
    if (ctx == null || !ctx.mounted) return;
    final editable = _findEditableTextState(ctx);
    if (editable == null) return;
    final sel = editable.textEditingValue.selection;
    if (!sel.isValid) return;
    final render = editable.renderEditable;
    if (!render.attached || !render.hasSize) return;
    final caret = render.getLocalRectForCaret(sel.extent);
    final media = MediaQuery.of(context);
    var visible = Rect.fromLTWH(
      0,
      0,
      media.size.width,
      math.max(0.0, media.size.height - media.viewInsets.bottom),
    );
    RenderObject? node = render.parent;
    while (node != null) {
      if (node is RenderAbstractViewport && node is RenderBox) {
        final box = node as RenderBox;
        if (box.hasSize) {
          visible =
              visible.intersect(box.localToGlobal(Offset.zero) & box.size);
        }
      }
      node = node.parent;
    }
    if (visible.isEmpty) return;
    final inflated = caret.inflate(6);
    final target = inflated.height <= visible.height ? inflated : caret;
    final globalTop = render.localToGlobal(target.topCenter);
    final globalBottom = render.localToGlobal(target.bottomCenter);
    // Preserve user scroll position when the caret is already inside visible bounds.
    if (visible.contains(globalTop) && visible.contains(globalBottom)) return;
    render.showOnScreen(rect: target, duration: Duration.zero);
  }

  @override
  void initState() {
    super.initState();
    for (final line in _doc.lines) {
      _blocks.add(_createBlockFromLine(line));
    }
    _wordCount = LocalNoteWordLimit.count(
      title: _title.text,
      lines: _doc.lines,
    );
    _wordCountNotifier.value = _wordCount;
    _activeToolbarFlags.value = _computeActiveToolbarFlags();
    _title.addListener(_onTitleChanged);
    _tagInput.addListener(_onTagInputChanged);
    _disposePasteListener = _imageAdapter.listenForImagePaste(
      _onImagePasted,
      canHandlePaste: _canHandleImagePaste,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.busy) return;
      switch (widget.session.initialFocus) {
        case _EditorFocusTarget.title:
          _titleFocus.requestFocus();
        case _EditorFocusTarget.save:
          _saveButtonFocus.requestFocus();
      }
    });
  }

  _EditorBlock _createBlockFromLine(LocalNoteLine line) {
    if (line.isImage) {
      final b64 = line.imageBase64!;
      final bytes = _imageBytesCache.putIfAbsent(b64, () => base64Decode(b64));
      _thumbProviderFor(b64, bytes);
      return _EditorBlock.image(base64: b64);
    }
    final block = _EditorBlock.text(
      text: line.text,
      styles: line.styles,
      isChecklist: line.isChecklist,
      done: line.done,
    );
    _attachBlockListeners(block);
    return block;
  }

  ImageProvider _thumbProviderFor(String b64, Uint8List bytes) =>
      _imageThumbProviders.putIfAbsent(
        b64,
        () => ResizeImage.resizeIfNeeded(720, null, MemoryImage(bytes)),
      );

  void _evictProvider(ImageProvider provider) {
    final cache = PaintingBinding.instance.imageCache;
    // ResizeImage stores entries under ResizeImageKey, not the provider itself.
    provider.obtainKey(ImageConfiguration.empty).then((Object key) {
      cache.evict(key, includeLive: false);
    });
  }

  void _evictImageThumb(String b64) {
    final provider = _imageThumbProviders.remove(b64);
    if (provider != null) {
      _evictProvider(provider);
    }
    _imageBytesCache.remove(b64);
  }

  int _computeActiveToolbarFlags() {
    final ctrl = _activeTextBlock()?.controller;
    if (ctrl == null) return 0;
    var mask = 0;
    if (ctrl.hasStyle(LocalNoteTextStyle.bold)) {
      mask |= LocalNoteTextStyle.bold;
    }
    if (ctrl.hasStyle(LocalNoteTextStyle.italic)) {
      mask |= LocalNoteTextStyle.italic;
    }
    if (ctrl.hasStyle(LocalNoteTextStyle.underline)) {
      mask |= LocalNoteTextStyle.underline;
    }
    if (ctrl.hasStyle(LocalNoteTextStyle.strike)) {
      mask |= LocalNoteTextStyle.strike;
    }
    if (ctrl.hasStyle(LocalNoteTextStyle.heading)) {
      mask |= LocalNoteTextStyle.heading;
    }
    return mask;
  }

  void _attachBlockListeners(_EditorBlock block) {
    final controller = block.controller!;
    final focusNode = block.focusNode!;
    controller.addListener(() => _onBlockControllerChanged(block));
    focusNode.addListener(() {
      if (focusNode.hasFocus && mounted) {
        final idx = _blocks.indexOf(block);
        if (idx >= 0 && _activeBlockIndex != idx) {
          _activeBlockIndex = idx;
          _activeToolbarFlags.value = _computeActiveToolbarFlags();
          setState(() {});
        }
      }
    });
  }

  @override
  void dispose() {
    _mediaGen++;
    _disposePasteListener?.call();
    _disposePasteListener = null;
    _title.removeListener(_onTitleChanged);
    _tagInput.removeListener(_onTagInputChanged);
    _title.dispose();
    _tagInput.dispose();
    for (final block in _blocks) {
      block.dispose();
    }
    _blocks.clear();
    for (final provider in _imageThumbProviders.values) {
      _evictProvider(provider);
    }
    _imageThumbProviders.clear();
    _imageBytesCache.clear();
    _wordCountNotifier.dispose();
    _activeToolbarFlags.dispose();
    _editorScopeFocus.dispose();
    _titleFocus.dispose();
    _tagInputFocus.dispose();
    _deleteButtonFocus.dispose();
    _saveButtonFocus.dispose();
    _reloadNewerFocus.dispose();
    _saveAsCopyFocus.dispose();
    _addImageButtonFocus.dispose();
    super.dispose();
  }

  void _recomputeWordCount() {
    final count = LocalNoteWordLimit.count(
      title: _title.text,
      lines: _doc.lines,
    );
    _wordCount = count;
    if (_wordCountNotifier.value != count) {
      _wordCountNotifier.value = count;
    }
  }

  void _onTitleChanged() {
    if (_title.text == _lastTitle) return;
    _lastTitle = _title.text;
    _markDirty();
    _recomputeWordCount();
  }

  void _onTagInputChanged() {
    if (_tagInput.text == _lastTagInput) return;
    _lastTagInput = _tagInput.text;
    if (_tagInput.text.isNotEmpty) {
      _markDirty();
    }
    if (_tagError != null && mounted) {
      setState(() => _tagError = null);
    }
  }

  void _onBlockControllerChanged(_EditorBlock block) {
    final idx = _blocks.indexOf(block);
    if (idx < 0 || block.isImage) return;
    final controller = block.controller!;
    final nextText = controller.text;
    final nextStyles = controller.styles;
    final textChanged = nextText != block.lastText;
    final stylesChanged = !_sameStyleList(nextStyles, block.lastStyles);
    if (!textChanged && !stylesChanged) {
      // Selection-only change: update only the 5-button toolbar notifier so
      // long prose blocks, images, tags, and footer controls do not rebuild.
      if (_activeBlockIndex == idx && mounted) {
        _activeToolbarFlags.value = _computeActiveToolbarFlags();
      }
      return;
    }
    block.lastText = nextText;
    block.lastStyles = nextStyles;
    var newlineVisibilityChanged = false;
    if (textChanged) {
      final hasNewline = nextText.contains('\n');
      if (hasNewline != block.hadNewline) {
        block.hadNewline = hasNewline;
        newlineVisibilityChanged = true;
      }
      _doc.replaceText(idx, nextText);
      _recomputeWordCount();
    }
    _doc.replaceStyles(idx, nextStyles);
    _markDirty();
    if (_activeBlockIndex == idx && mounted) {
      _activeToolbarFlags.value = _computeActiveToolbarFlags();
    }
    if (newlineVisibilityChanged && mounted) {
      setState(() {});
    }
  }

  bool _sameStyleList(List<LocalStyleRun> a, List<LocalStyleRun> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void focusTitle() {
    if (mounted && _titleFocus.canRequestFocus) {
      _titleFocus.requestFocus();
    }
  }

  void focusDeleteButton() {
    if (mounted && _deleteButtonFocus.context != null) {
      _deleteButtonFocus.requestFocus();
    } else {
      focusTitle();
    }
  }

  void focusAfterDialogCancel() {
    if (!mounted) return;
    if (_isConflict) {
      if (widget.session.original != null &&
          _reloadNewerFocus.context != null) {
        _reloadNewerFocus.requestFocus();
        return;
      }
      if (_saveAsCopyFocus.context != null) {
        _saveAsCopyFocus.requestFocus();
        return;
      }
    }
    focusTitle();
  }

  Iterable<TextEditingController> _allControllers() sync* {
    yield _title;
    yield _tagInput;
    for (final block in _blocks) {
      if (block.controller != null) yield block.controller!;
    }
  }

  void _submitFromShortcut() {
    if (_saving || _mediaBusy || widget.busy) return;
    if (hasActiveTextComposition(_allControllers())) return;
    _submit();
  }

  void _markDirty() {
    if (!widget.dirtyNotifier.value) {
      widget.dirtyNotifier.value = true;
    }
  }

  void _setMediaBusy(bool busy) {
    _mediaBusy = busy;
    widget.onMediaBusyChanged(busy);
    if (mounted) {
      setState(() {});
    }
  }

  void _syncAllBlocksToDoc() {
    for (var i = 0; i < _blocks.length; i++) {
      final block = _blocks[i];
      if (block.isImage) continue;
      final controller = block.controller!;
      _doc.replaceText(i, controller.text);
      _doc.replaceStyles(i, controller.styles);
      if (block.isChecklist) {
        _doc.setDone(i, block.done);
      }
    }
  }

  LocalNoteDraft _buildDraft() {
    _syncAllBlocksToDoc();
    return _doc.toDraft(
      id: widget.session.draftId,
      title: _title.text,
      pinned: _pinned,
      important: _important,
    );
  }

  Future<void> _submit({bool saveAsCopy = false}) async {
    if (_saving || _mediaBusy || widget.busy) return;
    final pendingTag = _tagInput.text;
    if (pendingTag.trim().isNotEmpty) {
      try {
        _doc.addTag(pendingTag);
        _lastTagInput = '';
        _tagInput.clear();
        _tagError = null;
      } on FormatException catch (error) {
        setState(() {
          _tagError = error.message;
          _error =
              'Fix or clear the pending tag before saving. Your draft is still here.';
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _tagInputFocus.canRequestFocus) {
            _tagInputFocus.requestFocus();
          }
        });
        return;
      }
    } else if (pendingTag.isNotEmpty) {
      _lastTagInput = '';
      _tagInput.clear();
    }
    final draft = _buildDraft();
    final violation = LocalNoteContentBudget.validateDraft(
      draft,
      wordLimit: _wordLimit,
      graphemeCounter: countLocalGraphemes,
    );
    if (violation != null) {
      setState(() {
        _error = violation.message;
        _isConflict = false;
      });
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
      _isConflict = false;
    });
    try {
      await widget.onSave(draft, saveAsCopy: saveAsCopy);
    } on LocalStoreException catch (error) {
      if (!mounted) return;
      final isConflict = error.code == LocalStoreFailure.conflict ||
          error.code == LocalStoreFailure.deletedOrMissing;
      setState(() {
        _error = error.detail ?? widget.describeFailure(error.code);
        _isConflict = isConflict;
      });
      if (isConflict) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final recovery = _saveAsCopyFocus.context;
          if (recovery != null) {
            Scrollable.ensureVisible(recovery, alignment: 0.65);
          }
          if (widget.session.original != null &&
              _reloadNewerFocus.context != null) {
            _reloadNewerFocus.requestFocus();
          } else if (_saveAsCopyFocus.context != null) {
            _saveAsCopyFocus.requestFocus();
          }
        });
      }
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

  void _addTag() {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    final raw = _tagInput.text;
    try {
      _doc.addTag(raw);
      _lastTagInput = '';
      _tagInput.clear();
      setState(() => _tagError = null);
      _markDirty();
    } on FormatException catch (error) {
      setState(() => _tagError = error.message);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _tagInputFocus.canRequestFocus) {
        _tagInputFocus.requestFocus();
      }
    });
  }

  void _removeTag(String tag) {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    _doc.removeTag(tag);
    setState(() => _tagError = null);
    _markDirty();
  }

  int _resolveInsertIndex() {
    if (_blocks.isEmpty) return -1;
    if (_activeBlockIndex >= 0 && _activeBlockIndex < _blocks.length) {
      return _activeBlockIndex;
    }
    return _blocks.length - 1;
  }

  _EditorBlock? _activeTextBlock() {
    if (_activeBlockIndex >= 0 &&
        _activeBlockIndex < _blocks.length &&
        !_blocks[_activeBlockIndex].isImage) {
      return _blocks[_activeBlockIndex];
    }
    for (final block in _blocks) {
      if (!block.isImage) return block;
    }
    return null;
  }

  void _toggleStyle(int flag) {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    final block = _activeTextBlock();
    if (block == null) return;
    final idx = _blocks.indexOf(block);
    final controller = block.controller!;
    controller.toggleStyle(flag);
    final nextStyles = controller.styles;
    block.lastStyles = nextStyles;
    _doc.replaceStyles(idx, nextStyles);
    _markDirty();
    final changedActive = _activeBlockIndex != idx;
    _activeBlockIndex = idx;
    _activeToolbarFlags.value = _computeActiveToolbarFlags();
    if (changedActive && mounted) {
      setState(() {});
    }
  }

  void _addTextBlock() {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    final after = _resolveInsertIndex();
    final insertedAt = _doc.insertTextAfter(after);
    final block = _createBlockFromLine(_doc.lines[insertedAt]);
    setState(() {
      _blocks.insert(insertedAt, block);
      _activeBlockIndex = insertedAt;
    });
    _markDirty();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) block.focusNode?.requestFocus();
    });
  }

  void _addChecklistBlock() {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    final checklistCount = _blocks.where((b) => b.isChecklist).length;
    if (widget.session.original?.kind == NoteKind.todo &&
        checklistCount >= kLocalMaxChecklistItems &&
        !_doc.wasRich &&
        _doc.tags.isEmpty &&
        _doc.imageCount == 0 &&
        _doc.lines.every((l) => l.isChecklist)) {
      setState(() {
        _error = 'Keep checklists within $kLocalMaxChecklistItems items.';
      });
      return;
    }
    final after = _resolveInsertIndex();
    final insertedAt = _doc.insertChecklistAfter(after);
    final block = _createBlockFromLine(_doc.lines[insertedAt]);
    setState(() {
      _blocks.insert(insertedAt, block);
      _activeBlockIndex = insertedAt;
    });
    _markDirty();
    _recomputeWordCount();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) block.focusNode?.requestFocus();
    });
  }

  void _toggleBlockChecklist(int index) {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    if (index < 0 || index >= _blocks.length || _blocks[index].isImage) return;
    _syncAllBlocksToDoc();
    _doc.toggleLineChecklist(index);
    final updated = _doc.lines[index];
    setState(() {
      _blocks[index].isChecklist = updated.isChecklist;
      _blocks[index].done = updated.done;
      _activeBlockIndex = index;
    });
    _markDirty();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _blocks[index].focusNode?.requestFocus();
    });
  }

  void _splitBlockAtCursor(int index) {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    final block = _blocks[index];
    if (block.isImage) return;
    final controller = block.controller!;
    final caret = controller.selection.isValid
        ? controller.selection.extentOffset
        : controller.text.length;
    _syncAllBlocksToDoc();
    final newIdx = _doc.splitLineAt(index, caret);
    final head = _doc.lines[index];
    final tail = _doc.lines[newIdx];
    block.lastText = head.text;
    block.lastStyles = head.styles;
    block.hadNewline = head.text.contains('\n');
    controller.replaceContent(
      text: head.text,
      styles: head.styles,
      selection: TextSelection.collapsed(offset: head.text.length),
    );
    final tailBlock = _createBlockFromLine(tail);
    setState(() {
      _blocks.insert(newIdx, tailBlock);
      _activeBlockIndex = newIdx;
    });
    _markDirty();
    _recomputeWordCount();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) tailBlock.focusNode?.requestFocus();
    });
  }

  void _moveBlock(int index, int delta) {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    final target = index + delta;
    if (target < 0 || target >= _blocks.length) return;
    _syncAllBlocksToDoc();
    _doc.moveLine(index, target);
    setState(() {
      final block = _blocks.removeAt(index);
      _blocks.insert(target, block);
      _activeBlockIndex = target;
    });
    _markDirty();
  }

  void _removeBlock(int index) {
    if (_saving || widget.busy || _doc.isReadOnly) return;
    if (index < 0 || index >= _blocks.length) return;
    if (_blocks[index].isImage) {
      _confirmAndRemoveImage(index);
      return;
    }
    _doc.removeAt(index);
    setState(() {
      final removed = _blocks.removeAt(index);
      removed.dispose();
      if (_activeBlockIndex >= _blocks.length) {
        _activeBlockIndex = _blocks.length - 1;
      }
    });
    _markDirty();
    _recomputeWordCount();
  }

  int _remainingNewImageBudget() {
    final remainingAggregate = kLocalMaxAggregateImageBytes - _doc.imageBytes;
    if (remainingAggregate <= 0) return 0;
    return remainingAggregate < kLocalMaxNewImageBytes
        ? remainingAggregate
        : kLocalMaxNewImageBytes;
  }

  Future<void> _pickImage() async {
    if (_saving || widget.busy || _mediaBusy || _doc.isReadOnly) return;
    if (_doc.imageCount >= kLocalMaxImagesPerNote) {
      setState(() => _error = kLocalImageLimitMessage);
      return;
    }
    final remaining = _remainingNewImageBudget();
    if (remaining <= 0) {
      setState(() => _error = kLocalImageBytesMessage);
      return;
    }
    final gen = ++_mediaGen;
    final draftId = widget.session.draftId;
    _setMediaBusy(true);
    setState(() {
      _error = null;
      _mediaStatus = 'Processing image...';
    });
    try {
      final selection =
          await _imageAdapter.pickAndCompressImage(maxBytes: remaining);
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      if (selection == null) {
        setState(() => _mediaStatus = null);
        return;
      }
      _insertCompressedImage(selection);
    } on LocalMediaException catch (error) {
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      setState(() {
        _mediaStatus = null;
        _error = error.message;
      });
    } on FormatException catch (error) {
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      setState(() {
        _mediaStatus = null;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      setState(() {
        _mediaStatus = null;
        _error =
            'The image could not be added. Choose a JPEG, PNG, WebP or GIF image and try again.';
      });
    } finally {
      if (mounted && gen == _mediaGen) {
        _setMediaBusy(false);
      }
    }
  }

  bool _canHandleImagePaste() =>
      mounted &&
      !widget.isDialogOpen() &&
      !_saving &&
      !widget.busy &&
      !_mediaBusy &&
      !_doc.isReadOnly &&
      _editorScopeFocus.hasFocus &&
      !_tagInputFocus.hasFocus;

  Future<void> _onImagePasted(
    Future<Uint8List> Function() readBytes,
  ) async {
    if (!_canHandleImagePaste()) {
      return;
    }
    if (_doc.imageCount >= kLocalMaxImagesPerNote) {
      setState(() => _error = kLocalImageLimitMessage);
      return;
    }
    final remaining = _remainingNewImageBudget();
    if (remaining <= 0) {
      setState(() => _error = kLocalImageBytesMessage);
      return;
    }
    final gen = ++_mediaGen;
    final draftId = widget.session.draftId;
    _setMediaBusy(true);
    setState(() {
      _error = null;
      _mediaStatus = 'Processing pasted image...';
    });
    try {
      final raw = await readBytes();
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      final selection =
          await _imageAdapter.compressImageBytes(raw, maxBytes: remaining);
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      _insertCompressedImage(selection);
    } on LocalMediaException catch (error) {
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      setState(() {
        _mediaStatus = null;
        _error = error.message;
      });
    } on FormatException catch (error) {
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      setState(() {
        _mediaStatus = null;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted || gen != _mediaGen || draftId != widget.session.draftId) {
        return;
      }
      setState(() {
        _mediaStatus = null;
        _error =
            'The pasted image could not be added. Choose a JPEG, PNG, WebP or GIF image and try again.';
      });
    } finally {
      if (mounted && gen == _mediaGen) {
        _setMediaBusy(false);
      }
    }
  }

  void _insertCompressedImage(LocalImageSelection selection) {
    final after = _resolveInsertIndex();
    final insertedAt = _doc.insertImageAfter(after, selection.base64Jpeg);
    final block = _createBlockFromLine(_doc.lines[insertedAt]);
    final kb = (selection.rawByteLength / 1000).toStringAsFixed(1);
    setState(() {
      _blocks.insert(insertedAt, block);
      _activeBlockIndex = insertedAt;
      _mediaStatus = 'Image added ($kb KB).';
      _error = null;
    });
    _markDirty();
  }

  Future<void> _openImageViewer(int blockIndex) async {
    if (!mounted || widget.isDialogOpen()) return;
    if (blockIndex < 0 || blockIndex >= _blocks.length) return;
    final block = _blocks[blockIndex];
    final b64 = block.imageBase64;
    if (b64 == null) return;
    final bytes = _imageBytesCache.putIfAbsent(b64, () => base64Decode(b64));
    final imageBlocks = <int>[
      for (var i = 0; i < _blocks.length; i++)
        if (_blocks[i].isImage) i,
    ];
    final imagePosition = imageBlocks.indexOf(blockIndex) + 1;
    var removeRequested = false;
    widget.setDialogOpen(true);
    try {
      await showDialog<void>(
        useRootNavigator: false,
        context: context,
        barrierColor: Colors.black87,
        builder: (dialogContext) => LocalNoteImageViewer(
          bytes: bytes,
          imageIndex: imagePosition > 0 ? imagePosition : null,
          imageCount: imageBlocks.length,
          onRemove:
              _saving || widget.busy ? null : () => removeRequested = true,
        ),
      );
    } finally {
      widget.setDialogOpen(false);
    }
    if (!mounted) return;
    if (removeRequested) {
      await _confirmAndRemoveImage(blockIndex);
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          blockIndex < _blocks.length &&
          _blocks[blockIndex].viewButtonFocus?.context != null) {
        _blocks[blockIndex].viewButtonFocus!.requestFocus();
      }
    });
  }

  Future<void> _confirmAndRemoveImage(int blockIndex) async {
    if (!mounted || widget.isDialogOpen() || _saving || widget.busy) return;
    if (blockIndex < 0 ||
        blockIndex >= _blocks.length ||
        !_blocks[blockIndex].isImage) {
      return;
    }
    widget.setDialogOpen(true);
    bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        useRootNavigator: false,
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Remove image?'),
          content: const Text(
            'This removes the image from your draft. Save to keep the change in this browser.',
          ),
          actions: <Widget>[
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: context.colors.dangerText,
                foregroundColor: Theme.of(context).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Remove'),
            ),
          ],
        ),
      );
    } finally {
      widget.setDialogOpen(false);
    }
    if (!mounted) return;
    if (confirmed != true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            blockIndex < _blocks.length &&
            _blocks[blockIndex].viewButtonFocus?.context != null) {
          _blocks[blockIndex].viewButtonFocus!.requestFocus();
        }
      });
      return;
    }
    final removedB64 = _blocks[blockIndex].imageBase64;
    _doc.removeAt(blockIndex);
    setState(() {
      final removed = _blocks.removeAt(blockIndex);
      removed.dispose();
      if (removedB64 != null &&
          !_blocks.any((b) => b.imageBase64 == removedB64)) {
        _evictImageThumb(removedB64);
      }
      if (_activeBlockIndex >= _blocks.length) {
        _activeBlockIndex = _blocks.length - 1;
      }
      _mediaStatus = 'Image removed from draft.';
      _error = null;
    });
    _markDirty();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _addImageButtonFocus.context != null) {
        _addImageButtonFocus.requestFocus();
      }
    });
  }

  Widget _buildFormatButton({
    required String label,
    required IconData icon,
    required int flag,
    required bool enabled,
    required bool active,
  }) {
    return Tooltip(
      message: label,
      child: IconButton(
        onPressed: enabled ? () => _toggleStyle(flag) : null,
        isSelected: active,
        style: IconButton.styleFrom(
          minimumSize: const Size(44, 44),
          tapTargetSize: MaterialTapTargetSize.padded,
          backgroundColor:
              active ? context.colors.accentText.withValues(alpha: 0.14) : null,
          foregroundColor:
              active ? context.colors.accentText : context.colors.textPrimary,
          shape: const RoundedRectangleBorder(borderRadius: AppRadius.sm),
        ),
        icon: Icon(icon, size: 18),
      ),
    );
  }

  Widget _buildTagsSection(bool disabled) {
    final legacyOverflow = _doc.tags.length > kLocalMaxTagsPerNote;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Wrap(
          spacing: AppSpace.xs,
          runSpacing: AppSpace.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            if (legacyOverflow || _doc.tags.isNotEmpty)
              MonoLabel(
                legacyOverflow
                    ? '${_doc.tags.length} TAGS (LEGACY)'
                    : '${_doc.tags.length}/$kLocalMaxTagsPerNote TAGS',
                color: legacyOverflow
                    ? context.colors.dangerText
                    : context.colors.textSecondary,
              ),
            for (final tag in _doc.tags)
              InputChip(
                label: Text('#$tag'),
                labelStyle:
                    AppType.label.copyWith(color: context.colors.textPrimary),
                backgroundColor: context.colors.surface,
                materialTapTargetSize: MaterialTapTargetSize.padded,
                side: WidgetStateBorderSide.resolveWith((states) {
                  if (states.contains(WidgetState.focused)) {
                    return BorderSide(
                      color: context.colors.accentText,
                      width: 2.5,
                    );
                  }
                  return BorderSide(
                    color: context.colors.outlineStrong,
                    width: AppStroke.rule,
                  );
                }),
                deleteButtonTooltipMessage: 'Remove tag $tag',
                onDeleted: disabled ? null : () => _removeTag(tag),
              ),
          ],
        ),
        const SizedBox(height: AppSpace.xs),
        LayoutBuilder(
          builder: (context, bounds) {
            final textScale = MediaQuery.textScalerOf(context).scale(1);
            final stackInput = bounds.maxWidth < 420 || textScale > 1.4;
            final field = TextField(
              focusNode: _tagInputFocus,
              controller: _tagInput,
              enabled: !disabled,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _addTag(),
              decoration: const InputDecoration(
                enabledBorder: InputBorder.none,
                filled: false,
                contentPadding:
                    EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                prefixIcon: Icon(Icons.tag_rounded, size: 18),
                labelText: 'Add tag',
                hintText: 'Up to 3 tags, 15 chars each',
                isDense: true,
              ),
            );
            final button = OutlinedButton(
              onPressed: disabled ? null : _addTag,
              child: const Text('Add tag'),
            );
            if (stackInput) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  field,
                  const SizedBox(height: AppSpace.xs),
                  Align(alignment: Alignment.centerRight, child: button),
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(child: field),
                const SizedBox(width: AppSpace.sm),
                button,
              ],
            );
          },
        ),
        if (_tagError case final message?) ...<Widget>[
          const SizedBox(height: AppSpace.xs),
          Semantics(
            liveRegion: true,
            child: Text(
              message,
              style: AppType.bodySm.copyWith(color: context.colors.dangerText),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildToolbar(bool disabled) {
    final activeText = _activeTextBlock();
    final canFormat = !disabled && activeText != null;
    return EditorialModule(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpace.sm,
        vertical: AppSpace.xs,
      ),
      fill: context.colors.surface,
      child: ValueListenableBuilder<int>(
        valueListenable: _activeToolbarFlags,
        builder: (context, flags, _) => Wrap(
          spacing: AppSpace.xs,
          runSpacing: AppSpace.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            _buildFormatButton(
              label: 'Bold (Ctrl+B)',
              icon: AtomicIcons.bold,
              flag: LocalNoteTextStyle.bold,
              enabled: canFormat,
              active: (flags & LocalNoteTextStyle.bold) != 0,
            ),
            _buildFormatButton(
              label: 'Italic (Ctrl+I)',
              icon: AtomicIcons.italic,
              flag: LocalNoteTextStyle.italic,
              enabled: canFormat,
              active: (flags & LocalNoteTextStyle.italic) != 0,
            ),
            _buildFormatButton(
              label: 'Underline (Ctrl+U)',
              icon: AtomicIcons.underline,
              flag: LocalNoteTextStyle.underline,
              enabled: canFormat,
              active: (flags & LocalNoteTextStyle.underline) != 0,
            ),
            _buildFormatButton(
              label: 'Strikethrough',
              icon: Icons.format_strikethrough,
              flag: LocalNoteTextStyle.strike,
              enabled: canFormat,
              active: (flags & LocalNoteTextStyle.strike) != 0,
            ),
            _buildFormatButton(
              label: 'Heading',
              icon: AtomicIcons.letterT,
              flag: LocalNoteTextStyle.heading,
              enabled: canFormat,
              active: (flags & LocalNoteTextStyle.heading) != 0,
            ),
            const SizedBox(width: AppSpace.xs),
            TextButton.icon(
              onPressed: disabled ? null : _addTextBlock,
              icon: const Icon(AtomicIcons.notes, size: 16),
              label: const Text('Add text'),
            ),
            TextButton.icon(
              onPressed: disabled ? null : _addChecklistBlock,
              icon: const Icon(AtomicIcons.plus, size: 16),
              label: Text(widget.signedIn ? 'Add checklist item' : 'Add item'),
            ),
            TextButton.icon(
              focusNode: _addImageButtonFocus,
              onPressed: disabled || _mediaBusy ? null : _pickImage,
              icon: const Icon(AtomicIcons.photoPlus, size: 16),
              label: Text(
                'Add image (${_doc.imageCount}/$kLocalMaxImagesPerNote)',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBlockRow({
    required int index,
    required _EditorBlock block,
    required bool disabled,
    required int proseIndex,
    required int checklistIndex,
    required int imageIndex,
    required int totalImages,
  }) {
    if (block.isImage) {
      final b64 = block.imageBase64!;
      final bytes = _imageBytesCache.putIfAbsent(b64, () => base64Decode(b64));
      final kb = (bytes.length / 1000).toStringAsFixed(1);
      final label = totalImages > 1
          ? 'Image $imageIndex of $totalImages ($kb KB)'
          : 'Image ($kb KB)';
      return Padding(
        key: ObjectKey(block),
        padding: const EdgeInsets.only(bottom: AppSpace.sm),
        child: EditorialModule(
          fill: context.colors.surface,
          padding: const EdgeInsets.all(AppSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Semantics(
                button: true,
                label: '$label. Activate to view and zoom.',
                child: InkWell(
                  focusNode: block.viewButtonFocus,
                  borderRadius: AppRadius.sm,
                  onTap: () => _openImageViewer(index),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: ClipRRect(
                      borderRadius: AppRadius.sm,
                      child: Image(
                        image: _thumbProviderFor(b64, bytes),
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => const Padding(
                          padding: EdgeInsets.all(AppSpace.md),
                          child: Text('Image could not be displayed.'),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: AppSpace.xs),
              Row(
                children: <Widget>[
                  Expanded(
                    child: InkWell(
                      canRequestFocus: false,
                      excludeFromSemantics: true,
                      borderRadius: AppRadius.sm,
                      onTap: () => _openImageViewer(index),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: MonoLabel(label),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Move image $imageIndex up',
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: disabled || index == 0
                        ? null
                        : () => _moveBlock(index, -1),
                    icon: const Icon(Icons.arrow_upward, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Move image $imageIndex down',
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: disabled || index == _blocks.length - 1
                        ? null
                        : () => _moveBlock(index, 1),
                    icon: const Icon(Icons.arrow_downward, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Remove image $imageIndex',
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: disabled ? null : () => _removeBlock(index),
                    icon: const Icon(AtomicIcons.trash, size: 18),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final isChecklist = block.isChecklist;
    final label = isChecklist
        ? 'Item $checklistIndex'
        : (proseIndex == 1 ? 'Body' : 'Text $proseIndex');
    final moveUpTip =
        isChecklist ? 'Move item $checklistIndex up' : 'Move $label up';
    final moveDownTip =
        isChecklist ? 'Move item $checklistIndex down' : 'Move $label down';
    final removeTip =
        isChecklist ? 'Remove item $checklistIndex' : 'Remove $label';
    final platform = Theme.of(context).platform;

    final field = Shortcuts(
      shortcuts: buildLocalFormatShortcuts(platform),
      child: Actions(
        actions: <Type, Action<Intent>>{
          ToggleLocalStyleIntent: CallbackAction<ToggleLocalStyleIntent>(
            onInvoke: (intent) {
              if (!disabled &&
                  !hasActiveTextComposition(
                    <TextEditingController>[block.controller!],
                  )) {
                _activeBlockIndex = index;
                _toggleStyle(intent.flag);
              }
              return null;
            },
          ),
        },
        child: TextField(
          focusNode: block.focusNode,
          controller: block.controller,
          enabled: !disabled,
          minLines:
              !isChecklist && _blocks.length == 1 ? 4 : (isChecklist ? 1 : 2),
          maxLines: null,
          keyboardType: TextInputType.multiline,
          style: AppType.bodyMd.copyWith(
              fontSize: 18,
              decoration: isChecklist && block.done
                  ? TextDecoration.lineThrough
                  : null),
          decoration: InputDecoration(
            filled: false,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: UnderlineInputBorder(
                borderSide:
                    BorderSide(color: context.colors.accentText, width: 2)),
            contentPadding:
                const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
            labelText: label,
            hintText: isChecklist ? 'Checklist item...' : 'Write your note...',
          ),
        ),
      ),
    );

    return Padding(
      key: ObjectKey(block),
      padding: const EdgeInsets.only(bottom: AppSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              if (isChecklist)
                Checkbox(
                  semanticLabel: 'Item $checklistIndex complete',
                  value: block.done,
                  onChanged: disabled
                      ? null
                      : (value) {
                          setState(() => block.done = value ?? false);
                          _doc.setDone(index, block.done);
                          _markDirty();
                        },
                ),
              Expanded(child: field),
            ],
          ),
          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              spacing: 2,
              runSpacing: 2,
              children: <Widget>[
                IconButton(
                  tooltip:
                      isChecklist ? 'Convert to text' : 'Convert to checklist',
                  style: IconButton.styleFrom(
                    minimumSize: const Size(44, 44),
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  onPressed:
                      disabled ? null : () => _toggleBlockChecklist(index),
                  icon: Icon(
                    isChecklist ? AtomicIcons.notes : Icons.check_box_outlined,
                    size: 18,
                  ),
                ),
                if (block.controller!.text.contains('\n'))
                  IconButton(
                    tooltip: 'Split block at cursor',
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed:
                        disabled ? null : () => _splitBlockAtCursor(index),
                    icon: const Icon(Icons.call_split, size: 18),
                  ),
                if (_blocks.length > 1) ...<Widget>[
                  IconButton(
                    tooltip: moveUpTip,
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: disabled || index == 0
                        ? null
                        : () => _moveBlock(index, -1),
                    icon: const Icon(Icons.arrow_upward, size: 18),
                  ),
                  IconButton(
                    tooltip: moveDownTip,
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: disabled || index == _blocks.length - 1
                        ? null
                        : () => _moveBlock(index, 1),
                    icon: const Icon(Icons.arrow_downward, size: 18),
                  ),
                  IconButton(
                    tooltip: removeTip,
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: disabled ? null : () => _removeBlock(index),
                    icon: const Icon(AtomicIcons.x, size: 18),
                  ),
                ] else if (isChecklist)
                  IconButton(
                    tooltip: removeTip,
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: disabled ? null : () => _removeBlock(index),
                    icon: const Icon(AtomicIcons.x, size: 18),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _editorHeadingLabel() {
    if (widget.signedIn) return widget.session.isNew ? 'New note' : 'Edit note';
    final hasCheck = _blocks.any((b) => b.isChecklist);
    final hasProseOrImage = _blocks.any((b) => !b.isChecklist);
    final prefix = widget.session.isNew ? 'NEW' : 'EDIT';
    if (hasCheck && hasProseOrImage && _doc.sourceKind == NoteKind.text) {
      return '$prefix MIXED NOTE';
    }
    if (widget.session.kind == NoteKind.todo && !hasProseOrImage) {
      return '$prefix CHECKLIST';
    }
    if (widget.session.kind == NoteKind.todo && hasProseOrImage) {
      return '$prefix MIXED NOTE';
    }
    return '$prefix TEXT NOTE';
  }

  @override
  Widget build(BuildContext context) {
    final disabled = _saving || widget.busy;
    final saveDisabled = disabled || _mediaBusy;
    final platform = Theme.of(context).platform;
    final saveShortcut = localSaveShortcutLabel(platform: platform);
    final totalImages = _blocks.where((b) => b.isImage).length;
    var proseIdx = 0;
    var checklistIdx = 0;
    var imageIdx = 0;

    return Focus(
      focusNode: _editorScopeFocus,
      canRequestFocus: false,
      skipTraversal: true,
      child: Shortcuts(
        shortcuts: buildLocalEditorShortcuts(platform),
        child: Actions(
          actions: <Type, Action<Intent>>{
            SaveLocalNoteIntent: CallbackAction<SaveLocalNoteIntent>(
              onInvoke: (_) {
                _submitFromShortcut();
                return null;
              },
            ),
            CloseLocalWorkspaceIntent:
                CallbackAction<CloseLocalWorkspaceIntent>(
              onInvoke: (_) {
                if (!disabled) {
                  widget.onCancel();
                }
                return null;
              },
            ),
          },
          child: Builder(
            builder: (context) {
              final pinnedActions = MediaQuery.sizeOf(context).height -
                          MediaQuery.viewInsetsOf(context).bottom >=
                      560 &&
                  MediaQuery.textScalerOf(context).scale(1) <= 1.4;
              final actions = Wrap(
                spacing: AppSpace.sm,
                runSpacing: AppSpace.sm,
                alignment: WrapAlignment.end,
                children: <Widget>[
                  OutlinedButton(
                    onPressed: disabled ? null : widget.onCancel,
                    child: const Text('Cancel'),
                  ),
                  Tooltip(
                    message: _mediaBusy
                        ? 'Wait for image processing to finish'
                        : 'Save note ($saveShortcut)',
                    child: ElevatedButton(
                      focusNode: _saveButtonFocus,
                      onPressed: saveDisabled ? null : () => _submit(),
                      child: _saving
                          ? (MediaQuery.disableAnimationsOf(context)
                              ? const Text('Saving…')
                              : const SizedBox(
                                  height: 18,
                                  width: 18,
                                  child: CircularProgressIndicator(
                                    semanticsLabel: 'Saving note',
                                    strokeWidth: 2,
                                    valueColor: AlwaysStoppedAnimation<Color>(
                                      Colors.white,
                                    ),
                                  ),
                                ))
                          : const Text('Save'),
                    ),
                  ),
                ],
              );
              final editorContent = ConstrainedBox(
                key: _editorContentKey,
                constraints: const BoxConstraints(maxWidth: 800),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    LayoutBuilder(
                      builder: (context, bounds) {
                        final textScale =
                            MediaQuery.textScalerOf(context).scale(1);
                        final stackDelete = widget.onDelete != null &&
                            (bounds.maxWidth < 400 || textScale > 1.4);
                        final heading = Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            if (widget.signedIn)
                              Text(_editorHeadingLabel(),
                                  style: AppType.label.copyWith(
                                      color: context.colors.textSecondary))
                            else
                              MonoLabel(_editorHeadingLabel()),
                            const SizedBox(height: 2),
                            Text(
                              widget.signedIn
                                  ? 'Sync after saving to update your other devices.'
                                  : 'Device-local note',
                              style: AppType.bodySm,
                            ),
                          ],
                        );
                        final deleteBtn = widget.onDelete == null
                            ? null
                            : OutlinedButton.icon(
                                focusNode: _deleteButtonFocus,
                                onPressed: disabled ? null : widget.onDelete,
                                icon: const Icon(AtomicIcons.trash, size: 18),
                                label: const Text('Delete'),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: context.colors.dangerText,
                                  side: BorderSide(
                                    color: context.colors.dangerText,
                                    width: AppStroke.hairline,
                                  ),
                                ),
                              );
                        if (stackDelete) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              heading,
                              const SizedBox(height: AppSpace.sm),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: deleteBtn,
                              ),
                            ],
                          );
                        }
                        return Row(
                          children: <Widget>[
                            Expanded(child: heading),
                            if (deleteBtn != null) ...<Widget>[
                              const SizedBox(width: AppSpace.sm),
                              deleteBtn,
                            ],
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: AppSpace.md),
                    TextField(
                      focusNode: _titleFocus,
                      controller: _title,
                      enabled: !disabled,
                      maxLength: kLocalMaxTitleLength,
                      maxLengthEnforcement: MaxLengthEnforcement.none,
                      style: AppType.headlineMd
                          .copyWith(fontWeight: FontWeight.w600),
                      decoration: InputDecoration(
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: UnderlineInputBorder(
                            borderSide: BorderSide(
                                color: context.colors.accentText, width: 2)),
                        contentPadding: const EdgeInsets.symmetric(
                            vertical: 10, horizontal: 4),
                        labelText: 'Title',
                        hintText: 'Note title',
                      ),
                    ),
                    _buildTagsSection(disabled),
                    const SizedBox(height: AppSpace.sm),
                    _buildToolbar(disabled),
                    if (_mediaBusy) ...<Widget>[
                      const SizedBox(height: AppSpace.xs),
                      _buildLocalBusyIndicator(context, 'Processing image…'),
                    ],
                    if (_mediaStatus case final note?) ...<Widget>[
                      const SizedBox(height: AppSpace.xs),
                      Semantics(
                        liveRegion: true,
                        child:
                            MonoLabel(note, color: context.colors.accentText),
                      ),
                    ],
                    const SizedBox(height: AppSpace.sm),
                    if (_blocks.isEmpty)
                      EditorialModule(
                        padding: const EdgeInsets.all(AppSpace.sm + 4),
                        fill: context.colors.surface,
                        child: Text(
                          widget.session.kind == NoteKind.todo
                              ? 'No items yet. Use Add item, Add text, or Add image above.'
                              : 'No blocks yet. Use Add text, Add item, or Add image above.',
                          style: AppType.bodySm,
                        ),
                      )
                    else
                      for (var i = 0; i < _blocks.length; i++)
                        _buildBlockRow(
                          index: i,
                          block: _blocks[i],
                          disabled: disabled,
                          proseIndex:
                              !_blocks[i].isImage && !_blocks[i].isChecklist
                                  ? ++proseIdx
                                  : proseIdx,
                          checklistIndex: _blocks[i].isChecklist
                              ? ++checklistIdx
                              : checklistIdx,
                          imageIndex:
                              _blocks[i].isImage ? ++imageIdx : imageIdx,
                          totalImages: totalImages,
                        ),
                    const HairRule(),
                    const SizedBox(height: AppSpace.md),
                    Wrap(
                      spacing: AppSpace.lg,
                      runSpacing: AppSpace.xs,
                      children: <Widget>[
                        MergeSemantics(
                          child: InkWell(
                            canRequestFocus: false,
                            excludeFromSemantics: true,
                            borderRadius: AppRadius.sm,
                            onTap: disabled
                                ? null
                                : () {
                                    setState(() => _pinned = !_pinned);
                                    _markDirty();
                                  },
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 48),
                              child: Row(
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
                                  const Flexible(
                                    child:
                                        Text('Pinned', style: AppType.bodyMd),
                                  ),
                                  const SizedBox(width: AppSpace.sm),
                                ],
                              ),
                            ),
                          ),
                        ),
                        MergeSemantics(
                          child: InkWell(
                            canRequestFocus: false,
                            excludeFromSemantics: true,
                            borderRadius: AppRadius.sm,
                            onTap: disabled
                                ? null
                                : () {
                                    setState(() => _important = !_important);
                                    _markDirty();
                                  },
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 48),
                              child: Row(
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
                                  const Flexible(
                                    child: Text('Important',
                                        style: AppType.bodyMd),
                                  ),
                                  const SizedBox(width: AppSpace.sm),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (_error case final message?) ...<Widget>[
                      const SizedBox(height: AppSpace.md),
                      EditorialModule(
                        fill: Theme.of(context).colorScheme.errorContainer,
                        padding: const EdgeInsets.all(AppSpace.sm + 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Semantics(
                              key: ValueKey<String>('editor-err:$message'),
                              liveRegion: true,
                              child: Text(
                                message,
                                style: AppType.bodySm.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onErrorContainer),
                              ),
                            ),
                            if (_isConflict) ...<Widget>[
                              const SizedBox(height: AppSpace.sm),
                              Wrap(
                                spacing: AppSpace.sm,
                                runSpacing: AppSpace.sm,
                                children: <Widget>[
                                  if (widget.session.original != null)
                                    OutlinedButton(
                                      focusNode: _reloadNewerFocus,
                                      onPressed: disabled
                                          ? null
                                          : widget.onReloadNewer,
                                      child: const Text('Reload newer version'),
                                    ),
                                  ElevatedButton(
                                    focusNode: _saveAsCopyFocus,
                                    onPressed: saveDisabled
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
                    ],
                    const SizedBox(height: AppSpace.lg),
                    if (!pinnedActions) actions,
                    const SizedBox(height: AppSpace.xs + 2),
                    Wrap(
                      spacing: AppSpace.md,
                      runSpacing: AppSpace.xs,
                      alignment: WrapAlignment.spaceBetween,
                      children: <Widget>[
                        ValueListenableBuilder<int>(
                          valueListenable: _wordCountNotifier,
                          builder: (context, count, _) {
                            final over = count > _wordLimit.ceiling;
                            if (!over) {
                              return MonoLabel(
                                '$count / ${_wordLimit.label}',
                                color: context.colors.textSecondary,
                              );
                            }
                            return Semantics(
                              container: true,
                              label:
                                  '$count of ${_wordLimit.label}, over limit',
                              child: Wrap(
                                spacing: AppSpace.xs,
                                runSpacing: 2,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: <Widget>[
                                  MonoLabel(
                                    '$count / ${_wordLimit.label}',
                                    color: context.colors.dangerText,
                                  ),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Icon(
                                        Icons.error_outline,
                                        size: 14,
                                        color: context.colors.dangerText,
                                      ),
                                      const SizedBox(width: 4),
                                      MonoLabel(
                                        'OVER LIMIT',
                                        color: context.colors.dangerText,
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                        MonoLabel(
                          '$saveShortcut TO SAVE · ESC TO CLOSE',
                          color: context.colors.textSecondary,
                        ),
                      ],
                    ),
                  ],
                ),
              );
              return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                        child: SingleChildScrollView(
                      padding: const EdgeInsets.all(AppSpace.md),
                      child: Align(
                          alignment: Alignment.topCenter, child: editorContent),
                    )),
                    if (pinnedActions)
                      ColoredBox(
                          color: context.colors.surface,
                          child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  vertical: 10, horizontal: 16),
                              child: Center(
                                  child: ConstrainedBox(
                                      constraints:
                                          const BoxConstraints(maxWidth: 800),
                                      child: SizedBox(
                                          width: double.infinity,
                                          child: actions))))),
                  ]);
            },
          ),
        ),
      ),
    );
  }
}

Widget _buildLocalBusyIndicator(BuildContext context, String label) {
  if (!MediaQuery.disableAnimationsOf(context)) {
    return LinearProgressIndicator(
      minHeight: 2,
      semanticsLabel: label,
    );
  }
  return Semantics(
    liveRegion: true,
    label: label,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: context.colors.surfaceInset,
        border: Border(
          bottom: BorderSide(
            color: context.colors.accentText,
            width: AppStroke.offset,
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.md,
          vertical: AppSpace.xs,
        ),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.hourglass_top,
              size: 14,
              color: context.colors.accentText,
            ),
            const SizedBox(width: AppSpace.xs),
            Flexible(
              child: ExcludeSemantics(
                child: MonoLabel(label, color: context.colors.textPrimary),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _ChipFocusRing extends StatefulWidget {
  const _ChipFocusRing({
    required this.active,
    required this.ringColor,
    required this.child,
  });

  final bool active;
  final Color ringColor;
  final Widget child;

  @override
  State<_ChipFocusRing> createState() => _ChipFocusRingState();
}

class _ChipFocusRingState extends State<_ChipFocusRing> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final showRing = widget.active && _focused;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (hasFocus) {
        if (mounted && _focused != hasFocus) {
          setState(() => _focused = hasFocus);
        }
      },
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          widget.child,
          if (showRing)
            Positioned(
              left: -2,
              top: 2,
              right: -2,
              bottom: 2,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: AppRadius.std,
                    border: Border.all(
                      color: widget.ringColor,
                      width: 2.5,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

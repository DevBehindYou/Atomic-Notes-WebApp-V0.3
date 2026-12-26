import 'package:flutter/material.dart';

import '../database/note.dart' show NoteKind, newId;
import '../theme/app_tokens.dart';
import '../theme/app_theme.dart';
import '../theme/editorial.dart';
import 'local_notes_store.dart';
import 'local_notes_store_client.dart';
import 'local_workspace_commands.dart';
import 'local_workspace_search.dart';

/// Root widget for the explicit opt-in offline browser workspace (C40/C41).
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
    final focusColor = AppColors.signal.withValues(alpha: 0.14);
    final outlinedSide = WidgetStateProperty.resolveWith<BorderSide?>((states) {
      if (states.contains(WidgetState.focused)) {
        return const BorderSide(
          color: AppColors.signal,
          width: AppStroke.offset,
        );
      }
      return null;
    });
    final elevatedSide = WidgetStateProperty.resolveWith<BorderSide?>((states) {
      if (states.contains(WidgetState.focused)) {
        return const BorderSide(
          color: AppColors.signal,
          width: AppStroke.offset,
        );
      }
      return BorderSide.none;
    });
    final focusTheme = base.copyWith(
      focusColor: focusColor,
      hoverColor: AppColors.ink.withValues(alpha: 0.05),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: base.outlinedButtonTheme.style?.copyWith(side: outlinedSide),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: base.elevatedButtonTheme.style?.copyWith(side: elevatedSide),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          overlayColor: WidgetStateProperty.resolveWith<Color?>(
            (states) =>
                states.contains(WidgetState.focused) ? focusColor : null,
          ),
          side: outlinedSide,
        ),
      ),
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
  LocalSearchQuery _searchQuery = const LocalSearchQuery();
  int _snapshotRevision = 0;
  int _queryRevision = 0;
  LocalWorkspaceSearchIndex _searchIndex = LocalWorkspaceSearchIndex.empty();
  LocalSearchResult _searchResult = LocalSearchResult.empty();
  String _lastSearchText = '';
  String? _statusMessage;
  String? _errorMessage;
  bool _busy = false;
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

  void _rebuildIndexAndSearch(LocalNotesSnapshot snap) {
    final snapRev = ++_snapshotRevision;
    _searchIndex = LocalWorkspaceSearchIndex.fromSnapshot(
      snap,
      snapshotRevision: snapRev,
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
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _showShortcutsDialog() async {
    if (_dialogOpen || !mounted) return;
    _dialogOpen = true;
    final useMeta = localWorkspaceUsesMeta(Theme.of(context).platform);
    try {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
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
                  for (final binding in kLocalWorkspaceShortcuts) ...<Widget>[
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          SizedBox(
                            width: 152,
                            child: MonoLabel(
                              useMeta ? binding.macKeys : binding.keys,
                              color: AppColors.ink,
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
                  ],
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
        ),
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
    if (_busy || _dialogOpen || _phase != _LoadPhase.ready) return;
    if (!await _confirmDiscardIfDirty() || !mounted) return;
    _returnNoteId = null;
    _returnKind = kind;
    _editorDirty.value = false;
    setState(() {
      _activeEditor = _EditorSession(draftId: newId(), kind: kind);
      _statusMessage = null;
      _errorMessage = null;
    });
  }

  Future<void> _openEdit(LocalNoteRecord record) async {
    if (_busy || _dialogOpen || !record.isEditable) return;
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
        _syncNoteFocusNodes(updated);
        _rebuildIndexAndSearch(updated);
        _statusMessage = saveAsCopy
            ? 'Saved as a copy in this browser.'
            : 'Saved in this browser.';
        if (savedRecord != null && savedRecord.isEditable) {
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
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _confirmAndDelete(LocalNoteRecord record) async {
    if (_busy || _dialogOpen || !record.isEditable) return;
    _dialogOpen = true;
    bool? confirmed;
    try {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Delete note?'),
          content: const Text(
            'This marks the note as deleted in this browser and removes it from your note list.',
          ),
          actions: <Widget>[
            TextButton(
              autofocus: true,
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
          if (_phase == _LoadPhase.ready) ...<Widget>[
            compact
                ? IconButton(
                    focusNode: _shortcutsButtonFocus,
                    tooltip: 'Keyboard shortcuts',
                    onPressed: _showShortcutsDialog,
                    icon: const Icon(Icons.keyboard_outlined),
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
            const SizedBox(width: AppSpace.xs),
            compact
                ? IconButton(
                    focusNode: _refreshButtonFocus,
                    tooltip: 'Refresh notes',
                    onPressed: _busy ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  )
                : OutlinedButton.icon(
                    focusNode: _refreshButtonFocus,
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
          child: FocusTraversalGroup(child: _buildListPane()),
        ),
        Container(width: AppStroke.rule, color: AppColors.outlineVariant),
        Expanded(
          child: FocusTraversalGroup(
            child: _activeEditor != null
                ? _buildEditorPane(_activeEditor!)
                : _buildEmptyEditorHint(),
          ),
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

  Widget _buildSearchAndFilters() {
    final activeFilter = _searchQuery.filter;
    final hasText = _searchController.text.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        TextField(
          focusNode: _searchFieldFocus,
          controller: _searchController,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            labelText: 'Search notes',
            hintText: 'Title, text, checklist, or #tag',
            isDense: true,
            prefixIcon: const Icon(Icons.search, size: 18),
            suffixIcon: hasText
                ? IconButton(
                    tooltip: 'Clear search',
                    onPressed: _clearSearchText,
                    icon: const Icon(Icons.close, size: 18),
                  )
                : null,
          ),
        ),
        const SizedBox(height: AppSpace.sm),
        Wrap(
          spacing: AppSpace.xs,
          runSpacing: AppSpace.xs,
          children: <Widget>[
            _buildTypeChip('All', LocalNoteFilter.all, activeFilter),
            _buildTypeChip('Notes', LocalNoteFilter.notes, activeFilter),
            _buildTypeChip('To-dos', LocalNoteFilter.todos, activeFilter),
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
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      selectedColor: AppColors.ink,
      backgroundColor: AppColors.surfaceLowest,
      labelStyle: AppType.labelMono.copyWith(
        color: selected ? Colors.white : AppColors.ink,
      ),
      side: BorderSide(
        color: selected ? AppColors.ink : AppColors.outlineVariant,
        width: AppStroke.rule,
      ),
      onSelected: (isSelected) {
        if (isSelected && value != active) {
          _applySearchQuery(_searchQuery.copyWith(filter: value));
        }
      },
    );
  }

  Widget _buildFlagChip(
    String label, {
    required bool selected,
    required ValueChanged<bool> onSelected,
  }) {
    return FilterChip(
      label: Text(label),
      selected: selected,
      showCheckmark: true,
      checkmarkColor: Colors.white,
      visualDensity: VisualDensity.compact,
      selectedColor: AppColors.signal,
      backgroundColor: AppColors.surfaceLowest,
      labelStyle: AppType.labelMono.copyWith(
        color: selected ? Colors.white : AppColors.ink,
      ),
      side: BorderSide(
        color: selected ? AppColors.signal : AppColors.outlineVariant,
        width: AppStroke.rule,
      ),
      onSelected: onSelected,
    );
  }

  Widget _buildListPane() {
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
          controller: _listScrollController,
          slivers: <Widget>[
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                AppSpace.md,
                AppSpace.sm + 4,
                AppSpace.md,
                AppSpace.xs + 2,
              ),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _buildLocalNotice(),
                    _buildStatusBanner(),
                    const SizedBox(height: AppSpace.sm),
                    Wrap(
                      spacing: AppSpace.sm,
                      runSpacing: AppSpace.sm,
                      children: <Widget>[
                        ElevatedButton.icon(
                          focusNode: _newTextButtonFocus,
                          onPressed:
                              _busy ? null : () => _openCreate(NoteKind.text),
                          icon: const Icon(Icons.add, size: 18),
                          label: const Text('Text note'),
                        ),
                        OutlinedButton.icon(
                          focusNode: _newChecklistButtonFocus,
                          onPressed:
                              _busy ? null : () => _openCreate(NoteKind.todo),
                          icon: const Icon(Icons.checklist, size: 18),
                          label: const Text('Checklist'),
                        ),
                      ],
                    ),
                    const SizedBox(height: AppSpace.sm),
                    _buildSearchAndFilters(),
                    const SizedBox(height: AppSpace.sm),
                    SectionHeader(
                      filtered
                          ? 'Results (${visible.length})'
                          : 'Notes (${visible.length})',
                    ),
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
                          fill: AppColors.surfaceLowest,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              const MonoLabel('NO MATCHES'),
                              const SizedBox(height: AppSpace.xs),
                              const Text(
                                'No matching notes.',
                                style: AppType.bodyMedium15,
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
                      : const EditorialModule(
                          fill: AppColors.surfaceLowest,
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
                padding: const EdgeInsets.fromLTRB(
                  AppSpace.md,
                  0,
                  AppSpace.md,
                  AppSpace.lg,
                ),
                sliver: SliverList.separated(
                  itemCount: visible.length,
                  separatorBuilder: (_, __) =>
                      const SizedBox(height: AppSpace.sm),
                  itemBuilder: (context, index) => _buildNoteCard(
                    visible[index],
                    selected: _activeEditor?.original?.id == visible[index].id,
                  ),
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
        ),
      );
    }

    if (record.unsupported) {
      return ExcludeFocus(
        child: Semantics(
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
        ),
      );
    }

    final displayTitle =
        record.title.trim().isEmpty ? 'Untitled' : record.title.trim();
    final kindLabel = record.kind == NoteKind.todo ? 'Checklist' : 'Text';
    final subtitle = record.kind == NoteKind.todo
        ? '${record.doneCount}/${record.items.length} done'
        : record.preview;
    final focusNode = _noteFocusNodes.putIfAbsent(
      record.id,
      () => FocusNode(debugLabel: 'c41-note-${record.id}'),
    );

    return _LocalNoteCard(
      record: record,
      displayTitle: displayTitle,
      kindLabel: kindLabel,
      subtitle: subtitle,
      selected: selected,
      focusNode: focusNode,
      onTap: _busy ? null : () => _openEdit(record),
    );
  }

  Widget _buildEditorPane(_EditorSession session) {
    return _LocalNoteEditor(
      key: session.editorKey,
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
  const _LocalNoteCard({
    required this.record,
    required this.displayTitle,
    required this.kindLabel,
    required this.subtitle,
    required this.selected,
    required this.focusNode,
    required this.onTap,
  });

  final LocalNoteRecord record;
  final String displayTitle;
  final String kindLabel;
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
    return Material(
      color: widget.selected
          ? AppColors.surfaceLowest
          : AppColors.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.std,
        side: BorderSide(
          color: highlighted ? AppColors.signal : AppColors.outlineVariant,
          width: highlighted ? AppStroke.offset : AppStroke.rule,
        ),
      ),
      child: InkWell(
        focusNode: widget.focusNode,
        borderRadius: AppRadius.std,
        focusColor: AppColors.signal.withValues(alpha: 0.14),
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.all(AppSpace.sm + 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Wrap(
                spacing: AppSpace.xs,
                runSpacing: AppSpace.xs,
                children: <Widget>[
                  DataChip(
                    widget.kindLabel,
                    active: widget.selected,
                    activeColor: AppColors.signal,
                  ),
                  if (widget.record.pinned) const DataChip('Pinned'),
                  if (widget.record.important) const DataChip('Important'),
                ],
              ),
              const SizedBox(height: AppSpace.xs + 2),
              Text(
                widget.displayTitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppType.bodyMedium15,
              ),
              if (widget.subtitle.isNotEmpty) ...<Widget>[
                const SizedBox(height: 2),
                Text(
                  widget.subtitle,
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
}

class _EditableTodoItem {
  _EditableTodoItem({required String text, required this.done})
      : lastText = text,
        controller = TextEditingController(text: text);

  final TextEditingController controller;
  String lastText;
  bool done;
}

class _LocalNoteEditor extends StatefulWidget {
  const _LocalNoteEditor({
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
  late String _lastTitle = _title.text;
  late String _lastBody = _body.text;
  bool _saving = false;
  String? _error;
  bool _isConflict = false;
  final FocusNode _titleFocus = FocusNode(debugLabel: 'c41-editor-title');
  final FocusNode _deleteButtonFocus =
      FocusNode(debugLabel: 'c41-editor-delete');
  final FocusNode _saveButtonFocus = FocusNode(debugLabel: 'c41-editor-save');
  final FocusNode _reloadNewerFocus =
      FocusNode(debugLabel: 'c41-editor-reload-newer');
  final FocusNode _saveAsCopyFocus =
      FocusNode(debugLabel: 'c41-editor-save-copy');

  @override
  void initState() {
    super.initState();
    _title.addListener(_onTitleChanged);
    _body.addListener(_onBodyChanged);
    for (final item in _items) {
      item.controller.addListener(() => _onItemTextChanged(item));
    }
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

  @override
  void dispose() {
    _title.removeListener(_onTitleChanged);
    _body.removeListener(_onBodyChanged);
    _title.dispose();
    _body.dispose();
    for (final item in _items) {
      item.controller.dispose();
    }
    _titleFocus.dispose();
    _deleteButtonFocus.dispose();
    _saveButtonFocus.dispose();
    _reloadNewerFocus.dispose();
    _saveAsCopyFocus.dispose();
    super.dispose();
  }

  void _onTitleChanged() {
    if (_title.text == _lastTitle) return;
    _lastTitle = _title.text;
    _markDirty();
  }

  void _onBodyChanged() {
    if (_body.text == _lastBody) return;
    _lastBody = _body.text;
    _markDirty();
  }

  void _onItemTextChanged(_EditableTodoItem item) {
    if (item.controller.text == item.lastText) return;
    item.lastText = item.controller.text;
    _markDirty();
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
    yield _body;
    for (final item in _items) {
      yield item.controller;
    }
  }

  void _submitFromShortcut() {
    if (_saving || widget.busy) return;
    if (hasActiveTextComposition(_allControllers())) return;
    _submit();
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
      final isConflict = error.code == LocalStoreFailure.conflict ||
          error.code == LocalStoreFailure.deletedOrMissing;
      setState(() {
        _error = widget.describeFailure(error.code);
        _isConflict = isConflict;
      });
      if (isConflict) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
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

  void _addItem() {
    if (_items.length >= kLocalMaxChecklistItems) return;
    final item = _EditableTodoItem(text: '', done: false);
    item.controller.addListener(() => _onItemTextChanged(item));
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
      removed.controller.dispose();
    });
    _markDirty();
  }

  @override
  Widget build(BuildContext context) {
    final disabled = _saving || widget.busy;
    final isTodo = widget.session.kind == NoteKind.todo;
    final platform = Theme.of(context).platform;
    final saveShortcut = localSaveShortcutLabel(platform: platform);
    return Shortcuts(
      shortcuts: buildLocalEditorShortcuts(platform),
      child: Actions(
        actions: <Type, Action<Intent>>{
          SaveLocalNoteIntent: CallbackAction<SaveLocalNoteIntent>(
            onInvoke: (_) {
              _submitFromShortcut();
              return null;
            },
          ),
          CloseLocalWorkspaceIntent: CallbackAction<CloseLocalWorkspaceIntent>(
            onInvoke: (_) {
              if (!disabled) {
                widget.onCancel();
              }
              return null;
            },
          ),
        },
        child: SingleChildScrollView(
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
                        focusNode: _deleteButtonFocus,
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
                  focusNode: _titleFocus,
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
                    hintText:
                        isTodo ? 'Optional context...' : 'Write your note...',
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
                                  icon:
                                      const Icon(Icons.arrow_upward, size: 18),
                                ),
                                IconButton(
                                  tooltip: 'Move item ${i + 1} down',
                                  visualDensity: VisualDensity.compact,
                                  onPressed: disabled || i == _items.length - 1
                                      ? null
                                      : () => _moveItem(i, 1),
                                  icon: const Icon(Icons.arrow_downward,
                                      size: 18),
                                ),
                                IconButton(
                                  tooltip: 'Remove item ${i + 1}',
                                  visualDensity: VisualDensity.compact,
                                  onPressed:
                                      disabled ? null : () => _removeItem(i),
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
                                    focusNode: _reloadNewerFocus,
                                    onPressed:
                                        disabled ? null : widget.onReloadNewer,
                                    child: const Text('Reload newer version'),
                                  ),
                                ElevatedButton(
                                  focusNode: _saveAsCopyFocus,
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
                    Tooltip(
                      message: 'Save note ($saveShortcut)',
                      child: ElevatedButton(
                        focusNode: _saveButtonFocus,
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
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                      Colors.white),
                                ),
                              )
                            : const Text('Save'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpace.xs + 2),
                Align(
                  alignment: Alignment.centerRight,
                  child: MonoLabel(
                    '$saveShortcut TO SAVE · ESC TO CLOSE',
                    color: AppColors.slateData,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

import '../database/profile_store.dart';
import 'browser_record_boundary.dart';
import 'local_note_document.dart';
import 'local_notes_store.dart';

const BrowserOwnerContext kLocalBrowserOwnerContext = BrowserOwnerContext(
  owner: kLocalWorkspaceOwner,
  epoch: kLocalWorkspaceEpoch,
);

/// Durable IndexedDB adapter backed directly by [ProfileStore] under the
/// isolated [kLocalWorkspaceOwner] namespace.
///
/// Reuses existing owner-fence, exact-preimage, and tombstone contracts without
/// altering shared store behavior or touching any authenticated account DB.
final class LocalProfileNotesStore implements LocalNotesStore {
  LocalProfileNotesStore._(this._store)
      : _canWrite = null,
        _validate = null,
        _onSaved = null;

  /// The session, not this view, owns the database connection and sync lease.
  LocalProfileNotesStore.forAccount(
    this._store, {
    required bool Function() canWrite,
    required void Function(ProfileNote) validate,
    required void Function(ProfileSnapshot) onSaved,
  })  : _canWrite = canWrite,
        _validate = validate,
        _onSaved = onSaved {
    if (_store.context.owner == kLocalWorkspaceOwner) {
      throw const LocalStoreException(LocalStoreFailure.unavailable);
    }
  }

  final bool Function()? _canWrite;
  final void Function(ProfileNote)? _validate;
  final void Function(ProfileSnapshot)? _onSaved;

  Future<ProfileSnapshot> _commit(
      ProfileSnapshot before, ProfileNote note) async {
    _checkOpen();
    if (_canWrite?.call() == false) {
      throw const LocalStoreException(LocalStoreFailure.closed);
    }
    _validate?.call(note);
    final after = await _store.commit(before, [note]);
    _checkOpen();
    _onSaved?.call(after);
    return after;
  }

  final ProfileStore _store;
  bool _closed = false;

  static Future<LocalProfileNotesStore> open({
    BrowserOwnerContext context = kLocalBrowserOwnerContext,
  }) async {
    try {
      final store = await ProfileStore.open(context);
      return LocalProfileNotesStore._(store);
    } on BrowserRecordException catch (error) {
      throw LocalStoreException(_mapFailure(error.code));
    } catch (_) {
      throw const LocalStoreException(LocalStoreFailure.storageError);
    }
  }

  /// Exposes the database name used by the isolated local namespace for tests.
  static String get localDatabaseName =>
      ProfileStore.databaseName(kLocalWorkspaceOwner);

  @override
  Future<LocalNotesSnapshot> readSnapshot() async {
    _checkOpen();
    try {
      return project(await _store.read());
    } on BrowserRecordException catch (error) {
      throw LocalStoreException(_mapFailure(error.code));
    } catch (_) {
      throw const LocalStoreException(LocalStoreFailure.storageError);
    }
  }

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    _checkOpen();
    draft.validateBounds(
      wordLimit: const LocalNoteWordLimit(originalWords: 0),
    );
    try {
      final current = await _store.read();
      if (current.notes.containsKey(draft.id)) {
        throw const LocalStoreException(LocalStoreFailure.conflict);
      }
      final now = nextLocalTimestampUtc();
      final created = ProfileNote(
        id: draft.id,
        kind: draft.kind,
        title: draft.title,
        body: draft.body,
        items: <({String text, bool done})>[
          for (final item in draft.items) (text: item.text, done: item.done),
        ],
        pinned: draft.pinned,
        important: draft.important,
        deleted: false,
        createdAt: now,
        updatedAt: now,
        dirty: true,
        serverVersion: 0,
        syncedSig: '',
      );
      return project(await _commit(current, created));
    } on LocalStoreException {
      rethrow;
    } on BrowserRecordException catch (error) {
      throw LocalStoreException(_mapFailure(error.code));
    } catch (_) {
      throw const LocalStoreException(LocalStoreFailure.storageError);
    }
  }

  @override
  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) async {
    _checkOpen();
    if (expected.locked) {
      throw const LocalStoreException(LocalStoreFailure.locked);
    }
    if (expected.unsupported) {
      throw const LocalStoreException(LocalStoreFailure.unsupported);
    }
    if (draft.id != expected.id) {
      throw const LocalStoreException(LocalStoreFailure.invalidDraft);
    }
    if (draft.kind != expected.kind &&
        !LocalNoteDocument.isValidTodoToTextConversion(
          expected: expected,
          draft: draft,
        )) {
      throw const LocalStoreException(
        LocalStoreFailure.invalidDraft,
        detail: 'Unsupported note type conversion.',
      );
    }
    final expectedDoc = LocalNoteDocument.fromRecord(expected);
    if (expectedDoc.isReadOnly) {
      throw const LocalStoreException(
        LocalStoreFailure.unsupported,
        detail: kLocalUnsupportedFormatMessage,
      );
    }
    final originalWords = LocalNoteWordLimit.count(
      title: expected.title,
      lines: expectedDoc.lines,
    );
    draft.validateBounds(
      wordLimit: LocalNoteWordLimit(originalWords: originalWords),
    );

    try {
      final current = await _store.read();
      final latest = current.notes[expected.id];
      if (latest == null || latest.deleted) {
        throw const LocalStoreException(LocalStoreFailure.deletedOrMissing);
      }
      if (latest.locked) {
        throw const LocalStoreException(LocalStoreFailure.locked);
      }
      final latestRecord = _toRecord(latest);
      if (latestRecord.unsupported) {
        throw const LocalStoreException(LocalStoreFailure.unsupported);
      }
      if (!latestRecord.matchesPrecondition(expected)) {
        throw const LocalStoreException(LocalStoreFailure.conflict);
      }
      final updated = ProfileNote(
        id: latest.id,
        kind: draft.kind,
        title: draft.title,
        body: draft.body,
        items: <({String text, bool done})>[
          for (final item in draft.items) (text: item.text, done: item.done),
        ],
        pinned: draft.pinned,
        important: draft.important,
        deleted: false,
        createdAt: latest.createdAt,
        updatedAt: nextLocalTimestampUtc(priorIso: latest.updatedAt),
        dirty: true,
        serverVersion: latest.serverVersion,
        syncedSig: latest.syncedSig,
        writeRetry: latest.writeRetry,
      );
      return project(await _commit(current, updated));
    } on LocalStoreException {
      rethrow;
    } on BrowserRecordException catch (error) {
      throw LocalStoreException(_mapFailure(error.code));
    } catch (_) {
      throw const LocalStoreException(LocalStoreFailure.storageError);
    }
  }

  @override
  Future<LocalNotesSnapshot> deleteNote({
    required LocalNoteRecord expected,
  }) async {
    _checkOpen();
    if (expected.locked) {
      throw const LocalStoreException(LocalStoreFailure.locked);
    }
    if (expected.unsupported) {
      throw const LocalStoreException(LocalStoreFailure.unsupported);
    }

    try {
      final current = await _store.read();
      final latest = current.notes[expected.id];
      if (latest == null || latest.deleted) {
        throw const LocalStoreException(LocalStoreFailure.deletedOrMissing);
      }
      if (latest.locked) {
        throw const LocalStoreException(LocalStoreFailure.locked);
      }
      final latestRecord = _toRecord(latest);
      if (latestRecord.unsupported) {
        throw const LocalStoreException(LocalStoreFailure.unsupported);
      }
      if (!latestRecord.matchesPrecondition(expected)) {
        throw const LocalStoreException(LocalStoreFailure.conflict);
      }
      final tombstone = ProfileNote(
        id: latest.id,
        kind: latest.kind,
        title: latest.title,
        body: latest.body,
        items: latest.items,
        pinned: latest.pinned,
        important: latest.important,
        deleted: true,
        createdAt: latest.createdAt,
        updatedAt: nextLocalTimestampUtc(priorIso: latest.updatedAt),
        dirty: true,
        serverVersion: latest.serverVersion,
        syncedSig: latest.syncedSig,
        writeRetry: latest.writeRetry,
      );
      return project(
        await _commit(current, tombstone),
      );
    } on LocalStoreException {
      rethrow;
    } on BrowserRecordException catch (error) {
      throw LocalStoreException(_mapFailure(error.code));
    } catch (_) {
      throw const LocalStoreException(LocalStoreFailure.storageError);
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    if (_canWrite == null) _store.close();
  }

  void _checkOpen() {
    if (_closed) {
      throw const LocalStoreException(LocalStoreFailure.closed);
    }
  }

  static LocalNotesSnapshot project(ProfileSnapshot snapshot) =>
      LocalNotesSnapshot(<LocalNoteRecord>[
        for (final note in snapshot.notes.values) _toRecord(note),
      ]);

  static LocalNoteRecord _toRecord(ProfileNote note) {
    final locked = note.locked;
    final items = locked
        ? const <LocalTodoItem>[]
        : <LocalTodoItem>[
            for (final item in note.items)
              LocalTodoItem(text: item.text, done: item.done),
          ];
    final unsupported = isUnsupportedLocalRecord(
      locked: locked,
      kind: note.kind,
      title: locked ? '' : note.title,
      body: locked ? '' : note.body,
      items: items,
    );
    return LocalNoteRecord(
      id: note.id,
      kind: note.kind,
      title: locked ? '' : note.title,
      body: locked ? '' : note.body,
      items: items,
      pinned: note.pinned,
      important: note.important,
      deleted: note.deleted,
      createdAt: note.createdAt,
      updatedAt: note.updatedAt,
      locked: locked,
      unsupported: unsupported,
      contentSig: note.contentSig,
      serverVersion: note.serverVersion,
      syncedSig: note.syncedSig,
      writeRetry: note.writeRetry,
    );
  }

  static LocalStoreFailure _mapFailure(BrowserRecordFailure code) =>
      switch (code) {
        BrowserRecordFailure.limit => LocalStoreFailure.storageLimit,
        BrowserRecordFailure.preimageMismatch => LocalStoreFailure.conflict,
        BrowserRecordFailure.closed => LocalStoreFailure.closed,
        BrowserRecordFailure.invalidRecord => LocalStoreFailure.invalidDraft,
        BrowserRecordFailure.openFailed ||
        BrowserRecordFailure.openBlocked ||
        BrowserRecordFailure.openTimedOut ||
        BrowserRecordFailure.invalidSchema =>
          LocalStoreFailure.unavailable,
        BrowserRecordFailure.invalidBatch ||
        BrowserRecordFailure.request ||
        BrowserRecordFailure.enqueue ||
        BrowserRecordFailure.aborted ||
        BrowserRecordFailure.invalidContext ||
        BrowserRecordFailure.missingContext ||
        BrowserRecordFailure.malformedContext ||
        BrowserRecordFailure.contextMismatch ||
        BrowserRecordFailure.bootstrapRefused ||
        BrowserRecordFailure.transitionRefused ||
        BrowserRecordFailure.invalidPreimages ||
        BrowserRecordFailure.reservedKey ||
        BrowserRecordFailure.leaseHeld ||
        BrowserRecordFailure.leaseLost =>
          LocalStoreFailure.storageError,
      };
}

Future<LocalNotesStore> openLocalNotesStore() => LocalProfileNotesStore.open();

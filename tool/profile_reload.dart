import 'dart:js_interop';

import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';

@JS('location.pathname')
external JSString get _path;

@JS('location.replace')
external void _visit(JSString path);

@JS('location.reload')
external void _reload();

// Same-origin test oracle only. Never use it to restore the outbox.
@JS('window.name')
external JSString get _originalWire;
@JS('window.name')
external set _originalWire(JSString value);

const _id = '12345678-abcd-4321-aaaa-abcdef123456';
const _sealedId = '12345678-abcd-4321-aaaa-abcdef123457';
const _timestamp = '2026-01-02T03:04:05.678901Z';
const _serverTime = '2026-01-03T03:04:05.678Z';

ProfileNote draft(String body) => ProfileNote(
      id: _id,
      createdAt: _timestamp,
      updatedAt: _timestamp,
      body: body,
      important: true,
      dirty: true,
    );

void require(bool condition) {
  if (!condition) throw StateError('Invalid checkpoint');
}

// Each document opens its own handle on the same disposable origin.
Future<String> step(ProfileStore db) async {
  final snapshot = await db.read();
  final push = snapshot.push;
  if (_path.toDart == '/seed') {
    require(snapshot.notes.isEmpty && push == null);
    await db.commit(snapshot, [
      draft('synthetic'),
      ProfileNote(
          id: _sealedId,
          createdAt: _timestamp,
          updatedAt: _timestamp,
          payload: 'synthetic-sealed',
          dirty: true),
    ]);
    return '/reopen';
  }
  final saved = snapshot.notes[_id]!;
  final sealed = snapshot.notes[_sealedId]!;
  require(saved.updatedAt == _timestamp &&
      saved.dirty &&
      saved.important &&
      sealed.payload == 'synthetic-sealed');
  switch (_path.toDart) {
    case '/reopen':
      require(push == null && saved.body == 'synthetic' && sealed.dirty);
      final prepared = await db.preparePush(snapshot, [_id, _sealedId],
          mode: SyncEnvelopeMode.instant);
      _originalWire = prepared.push!.envelope.wireJson.toJS;
      return '/pending';
    case '/pending':
      require(push != null &&
          !push.acknowledged &&
          push.envelope.wireJson == _originalWire.toDart &&
          sealed.dirty);
      if (saved.body == 'synthetic') {
        // Simulate a lost response followed by offline editing and a hard reload.
        await db.commit(snapshot, [draft('newer')]);
        return '/pending';
      }
      require(saved.body == 'newer');
      await db.acknowledgePush(snapshot,
          requestId: push!.envelope.requestId,
          status: 200,
          response: {
            'ok': true,
            'results': [
              for (final id in [_id, _sealedId])
                {'id': id, 'ok': true, 'version': 1, 'updated_at': _serverTime},
            ]
          });
      return '/receipt';
    case '/receipt':
      require(push != null &&
          push.envelope.wireJson == _originalWire.toDart &&
          push.accepted?[_id] == 1 &&
          push.accepted?[_sealedId] == 1 &&
          saved.body == 'newer' &&
          saved.serverVersion == 0 &&
          sealed.dirty);
      await db.settlePush(snapshot);
      return '/settled';
    case '/settled':
      require(push == null &&
          saved.body == 'newer' &&
          saved.serverVersion == 1 &&
          saved.syncedSig == draft('synthetic').contentSig &&
          !sealed.dirty &&
          sealed.updatedAt == _serverTime &&
          sealed.serverVersion == 1 &&
          sealed.syncedSig == sealed.contentSig);
      return '/pass';
    default:
      throw StateError('Unknown checkpoint');
  }
}

Future<void> main() async {
  const owner = BrowserOwnerContext(owner: 'c31-reload-synthetic', epoch: 1);
  try {
    final db = await ProfileStore.open(owner);
    final String next;
    try {
      next = await step(db);
    } finally {
      db.close();
    }
    if (_path.toDart == next) {
      _reload();
    } else {
      _visit(next.toJS);
    }
    return;
  } catch (_) {
    // Never report browser content or record values.
    _visit('/fail'.toJS);
  }
}

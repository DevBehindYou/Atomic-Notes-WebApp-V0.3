import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:atomic_notes_webapp/api/browser_sync.dart';
import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';

@JS('location.pathname')
external JSString get _path;

@JS('location.search')
external JSString get _search;

@JS('fetch')
external JSPromise<_ProbeResponse> _probeFetch(JSString url, _ProbeInit init);

extension type _ProbeInit._(JSObject _) implements JSObject {
  external factory _ProbeInit({
    String method,
    JSString? body,
    JSAny? headers,
    String cache,
  });
}

extension type _ProbeResponse(JSObject _) implements JSObject {
  external int get status;
  external JSPromise<JSString> text();
}

@JS('navigator.locks.query')
external JSPromise<JSObject> _locksQuery();

Future<String> _locksDiag() async {
  try {
    final res = await _locksQuery().toDart;
    return jsonEncode(res.dartify());
  } catch (e) {
    return 'query_err:${e.runtimeType}';
  }
}

Future<Map<String, dynamic>> _call(String endpoint,
    [Map<String, Object?>? body]) async {
  final res = await _probeFetch(
    endpoint.toJS,
    _ProbeInit(
      method: body == null ? 'GET' : 'POST',
      body: body == null ? null : jsonEncode(body).toJS,
      headers: (body == null
              ? const <String, String>{}
              : const {'Content-Type': 'application/json'})
          .jsify(),
      cache: 'no-store',
    ),
  ).toDart;
  final raw = (await res.text().toDart).toDart;
  return jsonDecode(raw) as Map<String, dynamic>;
}

const _ownerA = BrowserOwnerContext(
    owner: '11111111-1111-4111-8111-111111111111', epoch: 1);
const _ownerB = BrowserOwnerContext(
    owner: '22222222-2222-4222-8222-222222222222', epoch: 1);
const _noteId = '33333333-3333-4333-8333-333333333333';
const _ts = '2026-12-23T12:00:00.000Z';

final class _LoopbackGateway extends GatewayClient {
  _LoopbackGateway(this.scenario, this.tab);
  final String scenario;
  final String tab;

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) async =>
      _call('/gw/pull?scenario=$scenario&tab=$tab&owner=$owner&after=$after');

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    final res = await _probeFetch(
      '/gw/push?scenario=$scenario&tab=$tab&owner=$owner'.toJS,
      _ProbeInit(
        method: 'POST',
        body: immutableEnvelope.toJS,
        headers: const {'Content-Type': 'application/json'}.jsify(),
        cache: 'no-store',
      ),
    ).toDart;
    final raw = (await res.text().toDart).toDart;
    return (status: res.status, data: jsonDecode(raw) as Map<String, dynamic>);
  }
}

ProfileNote _draft(String body,
        {int serverVersion = 0, String syncedSig = ''}) =>
    ProfileNote(
      id: _noteId,
      createdAt: _ts,
      updatedAt: _ts,
      body: body,
      important: true,
      dirty: true,
      serverVersion: serverVersion,
      syncedSig: syncedSig,
    );

/// Real multi-tab Chromium probe exercised by `tool/run_browser_multitab_proof.py`.
Future<void> main() async {
  final path = _path.toDart;
  final query = Uri.splitQueryString(_search.toDart.startsWith('?')
      ? _search.toDart.substring(1)
      : _search.toDart);
  final scenario = query['scenario'] ?? 'concurrent';

  try {
    if (scenario == 'isolated_context') {
      final db = await ProfileStore.open(_ownerB);
      try {
        final snap = await db.read();
        await _call('/event', {
          'scenario': scenario,
          'tab': path,
          'status': snap.notes.isEmpty && snap.push == null ? 'pass' : 'fail',
          'noteCount': snap.notes.length,
        });
      } finally {
        db.close();
      }
      return;
    }

    final db = await ProfileStore.open(_ownerA);
    try {
      if (path == '/seed') {
        final snap = await db.read();
        if (scenario == 'receipt_reload') {
          final seeded = await db.commit(snap, [_draft('receipt-seed')]);
          final prepared = await db.preparePush(seeded, [_noteId],
              mode: SyncEnvelopeMode.standard);
          await db.acknowledgePush(prepared,
              requestId: prepared.push!.envelope.requestId,
              status: 200,
              response: {
                'ok': true,
                'results': [
                  {
                    'id': _noteId,
                    'ok': true,
                    'version': 1,
                    'updated_at': _ts,
                  }
                ],
              });
        } else {
          await db.commit(snap, [_draft('$scenario-seed')]);
        }
        await _call('/event',
            {'scenario': scenario, 'tab': 'seed', 'status': 'seeded'});
        return;
      }

      if (scenario == 'concurrent') {
        final tab = path == '/tab-a' ? 'tab-a' : 'tab-b';
        if (tab == 'tab-b') {
          await _call('/wait?key=concurrent-a-inflight');
        }
        final gw = _LoopbackGateway(scenario, tab);
        String outcome;
        try {
          outcome = (await BrowserSync(gw, db).run()).name;
        } on SyncOwnershipLost catch (error) {
          outcome = 'ownership:${error.reason.name}';
        }
        final snap = await db.read();
        await _call('/event', {
          'scenario': scenario,
          'tab': tab,
          'status': 'done',
          'outcome': outcome,
          'pushPending': snap.push != null,
          'serverVersion': snap.notes[_noteId]?.serverVersion,
          'dirty': snap.notes[_noteId]?.dirty,
        });
        return;
      }

      if (scenario == 'crash_takeover') {
        final tab = path == '/tab-a' ? 'tab-a' : 'tab-b';
        int lockWaitMs = 0;
        if (tab == 'tab-b') {
          // Wait until Python abruptly closed Tab A via CDP, then confirm
          // Chrome drops the Web Lock well before the 30s durable TTL.
          await _call('/wait?key=crash-a-closed');
          final started = DateTime.now().millisecondsSinceEpoch;
          while (DateTime.now().millisecondsSinceEpoch - started < 8000) {
            final state = await _locksDiag();
            if (!state.contains('atomic.sync.v1.')) break;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          lockWaitMs = DateTime.now().millisecondsSinceEpoch - started;
        }
        final gw = _LoopbackGateway(scenario, tab);
        String outcome;
        try {
          outcome = (await BrowserSync(gw, db).run()).name;
        } on SyncOwnershipLost catch (error) {
          outcome = 'ownership:${error.reason.name}';
        }
        final snap = await db.read();
        await _call('/event', {
          'scenario': scenario,
          'tab': tab,
          'status': 'done',
          'outcome': outcome,
          'lockWaitMs': lockWaitMs,
          'pushPending': snap.push != null,
          'serverVersion': snap.notes[_noteId]?.serverVersion,
          'dirty': snap.notes[_noteId]?.dirty,
        });
        return;
      }

      if (scenario == 'receipt_reload') {
        final gw = _LoopbackGateway(scenario, 'tab-b');
        final outcome = (await BrowserSync(gw, db).run()).name;
        final snap = await db.read();
        await _call('/event', {
          'scenario': scenario,
          'tab': 'tab-b',
          'status': 'done',
          'outcome': outcome,
          'pushPending': snap.push != null,
          'serverVersion': snap.notes[_noteId]?.serverVersion,
          'dirty': snap.notes[_noteId]?.dirty,
        });
        return;
      }

      if (scenario == 'stale_delayed') {
        final tab = path == '/tab-a' ? 'tab-a' : 'tab-b';
        final gw = _LoopbackGateway(scenario, tab);
        if (tab == 'tab-a') {
          // Disable heartbeat renewal to simulate a browser-frozen tab whose
          // timers paused while its HTTP request remained in flight.
          final leaseA = BrowserTabLease(db,
              holder: 'tab-a',
              ttlMs: 1200,
              heartbeatInterval: Duration.zero,
              useWebLocks: false);
          String outcome;
          try {
            outcome = (await BrowserSync(gw, db, lease: leaseA).run()).name;
          } on SyncOwnershipLost catch (error) {
            outcome = 'ownership:${error.reason.name}';
          }
          final snap = await db.read();
          await _call('/event', {
            'scenario': scenario,
            'tab': tab,
            'status': 'done',
            'outcome': outcome,
            'pushPending': snap.push != null,
            'serverVersion': snap.notes[_noteId]?.serverVersion,
            'dirty': snap.notes[_noteId]?.dirty,
            'body': snap.notes[_noteId]?.body,
          });
          return;
        }
        // Tab B waits for Tab A's lease to stall & expire, takes over,
        // replays same requestId, commits a newer draft, and releases Tab A.
        await _call('/wait?key=stale-a-inflight');
        await Future<void>.delayed(const Duration(milliseconds: 1600));
        final leaseB = BrowserTabLease(db,
            holder: 'tab-b', ttlMs: 30000, useWebLocks: false);
        final outcome = (await BrowserSync(gw, db, lease: leaseB).run()).name;
        final settled = await db.read();
        await db.commit(settled, [
          _draft('newer-after-takeover',
              serverVersion: 1, syncedSig: settled.notes[_noteId]!.syncedSig),
        ]);
        await _call('/event', {
          'scenario': scenario,
          'tab': 'tab-b',
          'status': 'done',
          'outcome': outcome,
          'pushPending': settled.push != null,
          'serverVersion': settled.notes[_noteId]?.serverVersion,
          'dirty': true,
          'body': 'newer-after-takeover',
        });
        return;
      }
    } finally {
      db.close();
    }
  } catch (error) {
    await _call('/event', {
      'scenario': scenario,
      'tab': path,
      'status': 'fatal',
      'error': error.runtimeType.toString(),
    });
  }
}

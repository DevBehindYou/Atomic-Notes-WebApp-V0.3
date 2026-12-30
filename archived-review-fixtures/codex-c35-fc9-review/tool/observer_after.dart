import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/security/vault_crypto.dart';
import 'package:atomic_notes_webapp/security/vault_lifecycle.dart';
import 'package:atomic_notes_webapp/security/vault_lifecycle_hooks.dart';
import 'package:atomic_notes_webapp/security/vault_worker_client.dart';
import 'package:atomic_notes_webapp/security/vault_worker_protocol.dart';
import 'package:cryptography/dart.dart';

import '../test/fixtures/security/vault_vectors.dart';

@JS('location.pathname')
external JSString get _pathname;

@JS('location.href')
external JSString get _href;

@JS('fetch')
external JSPromise<JSObject> _fetch(JSString url, JSObject init);

@JS('window.localStorage.length')
external int get _localStorageLength;

@JS('window.sessionStorage.length')
external int get _sessionStorageLength;

@JS('window.dispatchEvent')
external bool _dispatchWindowEvent(JSObject event);

@JS('document.dispatchEvent')
external bool _dispatchDocumentEvent(JSObject event);

@JS('Event')
external JSFunction get _eventCtor;

@JS('PageTransitionEvent')
external JSFunction get _pageTransitionEventCtor;

@JS('Object.defineProperty')
external JSObject _defineProperty(
  JSObject target,
  JSString prop,
  JSObject descriptor,
);

@JS('indexedDB.databases')
external JSPromise<JSArray<JSObject>> _indexedDbDatabases();

Future<void> _post(String role, Map<String, Object?> payload) async {
  final headers = JSObject();
  headers.setProperty('Content-Type'.toJS, 'application/json'.toJS);
  final init = JSObject();
  init.setProperty('method'.toJS, 'POST'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  init.setProperty('headers'.toJS, headers);
  init.setProperty('body'.toJS, jsonEncode(payload).toJS);
  await _fetch('/event?role=$role'.toJS, init).toDart;
}

Future<void> _signal(String name) async {
  final init = JSObject();
  init.setProperty('method'.toJS, 'POST'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  await _fetch('/signal?name=${Uri.encodeQueryComponent(name)}'.toJS, init)
      .toDart;
}

Future<void> _waitBarrier(String name) async {
  final init = JSObject();
  init.setProperty('method'.toJS, 'GET'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  await _fetch('/wait?name=${Uri.encodeQueryComponent(name)}'.toJS, init)
      .toDart;
}

Future<void> _postSessionTag(String tab, String sessionRef) async {
  final digest = const DartSha256().hashSync(utf8.encode(sessionRef)).bytes;
  final tag = digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  final headers = JSObject();
  headers.setProperty('Content-Type'.toJS, 'application/json'.toJS);
  final init = JSObject();
  init.setProperty('method'.toJS, 'POST'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  init.setProperty('headers'.toJS, headers);
  init.setProperty('body'.toJS, jsonEncode(<String, String>{'tag': tag}).toJS);
  await _fetch('/tag?tab=${Uri.encodeQueryComponent(tab)}'.toJS, init).toDart;
}

Future<void> _diag(String step) async {
  try {
    final init = JSObject();
    init.setProperty('method'.toJS, 'POST'.toJS);
    init.setProperty('cache'.toJS, 'no-store'.toJS);
    await _fetch('/diag?step=${Uri.encodeQueryComponent(step)}'.toJS, init)
        .toDart;
  } catch (_) {}
}

VaultOwnerContext _fromBrowserContext(BrowserOwnerContext ctx) =>
    VaultOwnerContext(owner: ctx.owner, epoch: ctx.epoch);

bool _contentMatches(VaultNoteContent actual, VaultNoteFixture expected) {
  if (actual.title != expected.title || actual.body != expected.body) {
    return false;
  }
  if (actual.items.length != expected.items.length) return false;
  for (var i = 0; i < expected.items.length; i++) {
    if (actual.items[i]['t'] != expected.items[i]['t'] ||
        actual.items[i]['d'] != expected.items[i]['d']) {
      return false;
    }
  }
  return true;
}

bool _isValidSealedEnvelope(String payload) {
  try {
    final raw = base64Decode(payload);
    return raw.length >= VaultCrypto.nonceLength + VaultCrypto.macLength &&
        payload.length <= VaultKdfProfile.maxPayloadLength;
  } catch (_) {
    return false;
  }
}

Future<bool> _isStorageClean() async {
  if (_localStorageLength != 0 || _sessionStorageLength != 0) return false;
  final href = _href.toDart;
  for (final word in kFixturePhrase) {
    if (href.contains(word)) return false;
  }
  if (href.contains(kFixtureOwner) ||
      href.contains(kFixtureProductionVerifier.substring(0, 16))) {
    return false;
  }
  try {
    final dbs = (await _indexedDbDatabases().toDart).toDart;
    for (final db in dbs) {
      final name = (db.getProperty('name'.toJS) as JSString?)?.toDart ?? '';
      if (name.toLowerCase().contains('vault')) return false;
    }
  } catch (_) {
    // Some contexts omit indexedDB.databases(); rely on storage length + no IDB writes.
  }
  return true;
}

void _dispatchPageEvent(String name, {required bool persisted}) {
  final opts = JSObject();
  opts.setProperty('persisted'.toJS, persisted.toJS);
  final ev = _pageTransitionEventCtor.callAsConstructor<JSObject>(
    name.toJS,
    opts,
  );
  _dispatchWindowEvent(ev);
}

void _dispatchHiddenVisibility() {
  final doc = globalContext.getProperty('document'.toJS)! as JSObject;
  final hiddenDesc = JSObject();
  hiddenDesc.setProperty('configurable'.toJS, true.toJS);
  hiddenDesc.setProperty('get'.toJS, (() => 'hidden'.toJS).toJS);
  _defineProperty(doc, 'visibilityState'.toJS, hiddenDesc);
  final ev = _eventCtor.callAsConstructor<JSObject>('visibilitychange'.toJS);
  _dispatchDocumentEvent(ev);
  final visibleDesc = JSObject();
  visibleDesc.setProperty('configurable'.toJS, true.toJS);
  visibleDesc.setProperty('get'.toJS, (() => 'visible'.toJS).toJS);
  _defineProperty(doc, 'visibilityState'.toJS, visibleDesc);
}

final class _CapturingWorkerClient implements VaultWorkerClient {
  _CapturingWorkerClient(this._inner);

  final VaultWorkerClient _inner;
  void Function(VaultWorkerReply reply)? _onReply;
  final List<VaultWorkerReply> capturedReplies = <VaultWorkerReply>[];
  final Completer<void> unlockDispatched = Completer<void>();
  String? lastJobId;
  int? lastGeneration;
  String? lastOwner;
  int? lastEpoch;
  String? lastSessionRef;
  bool terminated = false;

  @override
  void attach({
    required void Function(VaultWorkerReply reply) onReply,
    required void Function(VaultFailure failure) onError,
  }) {
    _onReply = onReply;
    _inner.attach(
      onReply: (reply) {
        capturedReplies.add(reply);
        onReply(reply);
      },
      onError: onError,
    );
  }

  void replay(VaultWorkerReply reply) {
    _onReply?.call(reply);
  }

  @override
  void start() => _inner.start();

  @override
  void sendUnlock({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required String verifier,
    required VaultKdfProfile kdf,
    required Uint8List phraseBytes,
  }) {
    lastJobId = jobId;
    lastGeneration = generation;
    lastOwner = owner;
    lastEpoch = epoch;
    lastSessionRef = sessionRef;
    _inner.sendUnlock(
      jobId: jobId,
      generation: generation,
      owner: owner,
      epoch: epoch,
      sessionRef: sessionRef,
      verifier: verifier,
      kdf: kdf,
      phraseBytes: phraseBytes,
    );
    if (!unlockDispatched.isCompleted) {
      unlockDispatched.complete();
    }
  }

  @override
  void sendSeal({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required VaultNoteContent content,
  }) =>
      _inner.sendSeal(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        content: content,
      );

  @override
  void sendOpen({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required int encVersion,
    required String payload,
  }) =>
      _inner.sendOpen(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        encVersion: encVersion,
        payload: payload,
      );

  @override
  void sendLock(int generation) => _inner.sendLock(generation);

  @override
  void terminate() {
    terminated = true;
    _inner.terminate();
  }
}

Future<void> _runReopen() async {
  final controller = BrowserVaultController(
    workerFactory: () =>
        createBrowserVaultWorker(scriptUrl: '/vault_worker.js'),
  );
  final startsLocked = !controller.isUnlocked &&
      controller.status == VaultSessionStatus.locked &&
      controller.sessionRef == null;
  final storageClean = await _isStorageClean();
  controller.dispose();
  await _post('reopen', <String, Object?>{
    'startsLocked': startsLocked,
    'storageClean': storageClean,
  });
}

Future<void> _runTabA() async {
  final owner1 = _fromBrowserContext(
    const BrowserOwnerContext(owner: kFixtureOwner, epoch: 1),
  );
  const descriptor = VaultDescriptor(
    owner: kFixtureOwner,
    verifier: kFixtureProductionVerifier,
  );
  final phrase = kFixturePhrase.join(' ');
  var spawns = 0;
  final controller = BrowserVaultController(
    workerFactory: () {
      spawns++;
      return createBrowserVaultWorker(scriptUrl: '/vault_worker.js');
    },
  );
  final hooks = attachVaultLifecycleHooks(controller);
  var realHiddenObserved = false;
  final doc = globalContext.getProperty('document'.toJS)! as JSObject;
  final obsListener = ((JSAny? _) {
    try {
      final state =
          (doc.getProperty('visibilityState'.toJS) as JSString?)?.toDart;
      if (state == 'hidden') {
        realHiddenObserved = true;
      }
    } catch (_) {}
  }).toJS;
  doc.callMethod('addEventListener'.toJS, 'visibilitychange'.toJS, obsListener);
  try {
    final unlockRes = await controller.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    var ok = unlockRes.unlocked &&
        controller.isUnlocked &&
        unlockRes.sessionRef != null;
    if (unlockRes.sessionRef != null) {
      await _postSessionTag('tab-a', unlockRes.sessionRef!);
    }
    await _signal('tab-a-unlocked');
    await _waitBarrier('tab-b-unlocked');

    // Chrome fires a real visibilitychange(hidden) on Tab A when Tab B opens
    // in the foreground of the same window; accept ONLY that observed real
    // background hide OR an active session that our synthetic hide locks.
    await _diag(
      'tab_a_after_b_unlocked_${controller.isUnlocked}_rev_${controller.requiresRevalidation}_realHidden_$realHiddenObserved',
    );
    final spawnsBeforeHide = spawns;
    if (controller.isUnlocked) {
      _dispatchHiddenVisibility();
    } else if (!realHiddenObserved) {
      ok = false;
    }
    ok = ok && !controller.isUnlocked && controller.requiresRevalidation;
    final staleRes = await controller.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    ok = ok &&
        staleRes.failure == VaultFailure.sessionInvalidated &&
        spawns == spawnsBeforeHide;
    await _signal('tab-a-locked');
    await _waitBarrier('tab-b-verified-while-a-locked');

    final storageClean = await _isStorageClean();
    await _diag('tab_a_done_ok_${ok}_clean_$storageClean');
    await _post('tab-a', <String, Object?>{
      'ok': ok && storageClean,
      'storageClean': storageClean,
      'realHiddenObserved': realHiddenObserved,
    });
  } finally {
    try {
      doc.callMethod(
        'removeEventListener'.toJS,
        'visibilitychange'.toJS,
        obsListener,
      );
    } catch (_) {}
    hooks.detach();
    controller.dispose();
  }
}

Future<void> _runTabB() async {
  final owner1 = _fromBrowserContext(
    const BrowserOwnerContext(owner: kFixtureOwner, epoch: 1),
  );
  const descriptor = VaultDescriptor(
    owner: kFixtureOwner,
    verifier: kFixtureProductionVerifier,
  );
  final phrase = kFixturePhrase.join(' ');
  var spawns = 0;
  final controller = BrowserVaultController(
    workerFactory: () {
      spawns++;
      return createBrowserVaultWorker(scriptUrl: '/vault_worker.js');
    },
  );
  try {
    final startsLocked = !controller.isUnlocked &&
        controller.status == VaultSessionStatus.locked &&
        controller.sessionRef == null;
    final storageCleanStart = await _isStorageClean();

    // Unlock Tab B concurrently while Tab A is already unlocked.
    final unlockRes = await controller.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    await _diag(
      'tab_b_unlock_${unlockRes.unlocked}_${unlockRes.failure?.name}_unlocked_${controller.isUnlocked}',
    );
    var ok = startsLocked &&
        storageCleanStart &&
        unlockRes.unlocked &&
        controller.isUnlocked &&
        unlockRes.sessionRef != null;
    if (unlockRes.sessionRef != null) {
      await _postSessionTag('tab-b', unlockRes.sessionRef!);
    }
    await _signal('tab-b-unlocked');
    await _waitBarrier('tab-a-locked');

    // While Tab A is locked & invalidated, Tab B must stay unlocked and usable.
    ok = ok && controller.isUnlocked;
    if (ok) {
      final note = VaultNoteContent(
        title: 'Tab B independent note',
        body: 'Sealed while Tab A is locked',
        items: const <Map<String, Object?>>[],
      );
      final sealed = await controller.sealNote(note);
      final reopened =
          await controller.openNote(encVersion: 1, payload: sealed);
      ok = ok &&
          reopened.title == note.title &&
          reopened.body == note.body &&
          controller.isUnlocked;
    }

    // Independent logout on Tab B locks immediately and blocks stale unlocks.
    final spawnsBeforeLogout = spawns;
    await controller.logout(sendLogout: (_) async {});
    final blocked = await controller.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    ok = ok &&
        !controller.isUnlocked &&
        controller.requiresRevalidation &&
        blocked.failure == VaultFailure.sessionInvalidated &&
        spawns == spawnsBeforeLogout;

    await _signal('tab-b-verified-while-a-locked');
    final storageCleanEnd = await _isStorageClean();
    await _diag(
        'tab_b_done_ok_${ok}_startClean_${storageCleanStart}_endClean_$storageCleanEnd');
    await _post('tab-b', <String, Object?>{
      'startsLocked': startsLocked,
      'storageClean': storageCleanStart && storageCleanEnd,
      'ok': ok && storageCleanEnd,
    });
  } finally {
    controller.dispose();
  }
}

Future<void> _runCspBlocked() async {
  final controller = BrowserVaultController(
    workerFactory: () =>
        createBrowserVaultWorker(scriptUrl: '/vault_worker.js'),
    readyTimeout: const Duration(seconds: 5),
  );
  final ctx = _fromBrowserContext(
    const BrowserOwnerContext(owner: kFixtureOwner, epoch: 1),
  );
  const descriptor = VaultDescriptor(
    owner: kFixtureOwner,
    verifier: kFixtureProductionVerifier,
  );
  final result = await controller.unlock(
    context: ctx,
    descriptor: descriptor,
    phrase: kFixturePhrase.join(' '),
  );
  final ok = !result.unlocked &&
      !controller.isUnlocked &&
      (result.failure == VaultFailure.workerUnavailable ||
          result.failure == VaultFailure.workerFailed ||
          result.failure == VaultFailure.workerTimeout);
  controller.dispose();
  await _post('csp-blocked', <String, Object?>{'cspBlocked': ok});
}


Future<void> main() async {
  const old = VaultOwnerContext(owner:kFixtureOwner,epoch:1);
  const now = VaultOwnerContext(owner:kFixtureOwner,epoch:2);
  const other = VaultOwnerContext(owner:kFixtureOtherOwner,epoch:1);
  const descriptor = VaultDescriptor(owner:kFixtureOwner,verifier:kFixtureProductionVerifier);
  final rows = <String,Object?>{};
  for (final event in ['epoch','owner','current']) {
    var starts = 0;
    final c = BrowserVaultController(workerFactory: () {
      starts++;
      return createBrowserVaultWorker(scriptUrl:'/vault_worker.js');
    });
    try {
      c.bindContext(old);
      final active = event=='owner' ? other : now;
      if(event=='owner') { c.onOwnerChanged(other); } else { c.onEpochChanged(now); }
      c.revalidate(active);
      final before = c.generation;
      final r = await c.unlock(context:event=='current' ? now : old, descriptor:descriptor, phrase:kFixturePhrase.join(' '));
      rows[event] = <String,Object?>{
        'starts':starts,'preserved':c.context == active,
        'generationPreserved':before==c.generation,'unlocked':c.isUnlocked,
        'success':r.unlocked,'failure':r.failure?.name,'hasRef':r.sessionRef!=null,
      };
    } finally { c.dispose(); }
  }
  await _post('main',rows);
}

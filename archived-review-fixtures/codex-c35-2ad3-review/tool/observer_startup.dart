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
    await _diag('tab_a_unlock_${unlockRes.unlocked}_${unlockRes.failure?.name}_rev_${controller.requiresRevalidation}');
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

Future<void> _runMain() async {
  final scenarios = <String, bool>{};
  final metrics = <String, Object?>{};
  final owner1 = _fromBrowserContext(
    const BrowserOwnerContext(owner: kFixtureOwner, epoch: 1),
  );
  final owner1Epoch2 = _fromBrowserContext(
    const BrowserOwnerContext(owner: kFixtureOwner, epoch: 2),
  );
  final owner2 = _fromBrowserContext(
    const BrowserOwnerContext(owner: kFixtureOtherOwner, epoch: 1),
  );
  const descriptor = VaultDescriptor(
    owner: kFixtureOwner,
    verifier: kFixtureProductionVerifier,
  );
  final phrase = kFixturePhrase.join(' ');
  final sameLenReversedPhrase = kFixturePhrase.reversed.join(' ');
  final wrongPhrase = kFixtureWrongPhrase.join(' ');

  // 1. Production unlock (65536/3/1) + heartbeat + round-trip open/seal.
  String? crossWorkerSealed;
  final browserRoundtripNote = VaultNoteContent(
    title: 'Browser roundtrip Ω',
    body: 'Sealed inside dedicated worker — テスト 🔒',
    items: const <Map<String, Object?>>[
      <String, Object?>{'t': 'Worker kept key', 'd': true},
    ],
  );
  _CapturingWorkerClient? capturedFirst;
  var c1Spawns = 0;
  final c1 = BrowserVaultController(
    workerFactory: () {
      c1Spawns++;
      final client = _CapturingWorkerClient(
        createBrowserVaultWorker(scriptUrl: '/vault_worker.js'),
      );
      capturedFirst = client;
      return client;
    },
  );
  final hooks = attachVaultLifecycleHooks(c1);
  try {
    var heartbeatSamples = 0;
    var maxHeartbeatGapMs = 0;
    final sw = Stopwatch()..start();
    var lastMs = sw.elapsedMilliseconds;
    final timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      heartbeatSamples++;
      final now = sw.elapsedMilliseconds;
      final gap = now - lastMs;
      if (gap > maxHeartbeatGapMs) maxHeartbeatGapMs = gap;
      lastMs = now;
    });

    final unlockSw = Stopwatch()..start();
    await _diag('s1_unlock_start');
    final unlockRes = await c1.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    unlockSw.stop();
    await _diag(
      's1_unlock_done_${unlockRes.unlocked}_${unlockRes.failure?.name}_${unlockSw.elapsedMilliseconds}ms_hb$heartbeatSamples',
    );
    timer.cancel();
    sw.stop();

    final tailGap = sw.elapsedMilliseconds - lastMs;
    if (tailGap > maxHeartbeatGapMs) maxHeartbeatGapMs = tailGap;

    metrics['unlockElapsedMs'] = unlockSw.elapsedMilliseconds;
    metrics['heartbeatSamples'] = heartbeatSamples;
    metrics['maxHeartbeatGapMs'] = maxHeartbeatGapMs;

    var roundtripOk = unlockRes.unlocked &&
        c1.isUnlocked &&
        unlockRes.sessionRef != null &&
        !phrase.contains(unlockRes.sessionRef!) &&
        !kFixtureProductionVerifier.contains(unlockRes.sessionRef!) &&
        c1.peakActiveJobs == 1;

    final roundtripSw = Stopwatch()..start();
    if (roundtripOk) {
      for (var i = 0; i < kFixtureProductionNotes.length; i++) {
        final note = kFixtureProductionNotes[i];
        final opened = await c1.openNote(
          encVersion: 1,
          payload: note.sealedPayload,
        );
        await _diag('s1_open_${i}_ok');
        if (!_contentMatches(opened, note)) {
          roundtripOk = false;
          break;
        }
      }
      final sealed = await c1.sealNote(browserRoundtripNote);
      await _diag('s1_seal_ok');
      if (!_isValidSealedEnvelope(sealed) ||
          sealed.contains('Browser roundtrip')) {
        roundtripOk = false;
      } else {
        crossWorkerSealed = sealed;
        final reopened = await c1.openNote(encVersion: 1, payload: sealed);
        await _diag('s1_reopen_ok');
        if (reopened.title != browserRoundtripNote.title ||
            reopened.body != browserRoundtripNote.body ||
            reopened.items.length != 1) {
          roundtripOk = false;
        }
      }
    }
    roundtripSw.stop();
    metrics['roundtripSealOpenMs'] = roundtripSw.elapsedMilliseconds;
    scenarios['production_unlock_roundtrip'] =
        roundtripOk && heartbeatSamples >= 2;

    // 4. Lifecycle hooks: visibilitychange(hidden), pagehide, pageshow(persisted).
    await _diag('s4_lifecycle_start');
    final staleReply = capturedFirst?.capturedReplies
        .whereType<WorkerUnlockedReply>()
        .lastOrNull;
    var lifecycleOk = c1.isUnlocked;
    _dispatchHiddenVisibility();
    lifecycleOk = lifecycleOk &&
        !c1.isUnlocked &&
        c1.requiresRevalidation &&
        (capturedFirst?.terminated ?? false);
    c1.revalidate(owner1);
    lifecycleOk = lifecycleOk && !c1.isUnlocked && !c1.requiresRevalidation;

    // Trigger pagehide + bfcache pageshow(persisted: true) and verify locked.
    final relockRes = await c1.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    lifecycleOk = lifecycleOk && relockRes.unlocked && c1.isUnlocked;
    _dispatchPageEvent('pagehide', persisted: true);
    lifecycleOk = lifecycleOk && !c1.isUnlocked && c1.requiresRevalidation;
    _dispatchPageEvent('pageshow', persisted: true);
    lifecycleOk = lifecycleOk && !c1.isUnlocked && c1.requiresRevalidation;
    scenarios['lifecycle_visibility_pagehide_bfcache'] = lifecycleOk;

    // 5. Logout ordering: synchronous lock + revalidation gate before await & survives throw.
    c1.revalidate(owner1);
    final logoutUnlock = await c1.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    var lockedBeforeAwait = false;
    final gate = Completer<void>();
    final logoutFuture = c1.logout(
      sendLogout: (_) async {
        lockedBeforeAwait = !c1.isUnlocked &&
            c1.status == VaultSessionStatus.locked &&
            c1.requiresRevalidation;
        await gate.future;
        throw StateError('synthetic logout failure');
      },
    );
    final lockedSynchronously = !c1.isUnlocked &&
        c1.status == VaultSessionStatus.locked &&
        c1.requiresRevalidation;
    final spawnsAtLogout = c1Spawns;
    final blockedDuringLogout = await c1.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    gate.complete();
    var logoutThrew = false;
    try {
      await logoutFuture;
    } catch (_) {
      logoutThrew = true;
    }
    scenarios['logout_ordering'] = logoutUnlock.unlocked &&
        lockedSynchronously &&
        lockedBeforeAwait &&
        logoutThrew &&
        blockedDuringLogout.failure == VaultFailure.sessionInvalidated &&
        c1Spawns == spawnsAtLogout &&
        !c1.isUnlocked;

    // 6. Owner/epoch switch + stale reply replay + stale requests blocked until revalidate.
    c1.revalidate(owner1);
    final priorUnlock = await c1.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    var staleChecksOk = priorUnlock.unlocked && staleReply != null;
    final events = <({
      String name,
      void Function() trigger,
      VaultOwnerContext expectedContext,
      VaultOwnerContext revalidateCtx,
    })>[
      (
        name: 'epoch',
        trigger: () => c1.onEpochChanged(owner1Epoch2),
        expectedContext: owner1Epoch2,
        revalidateCtx: owner1Epoch2,
      ),
      (
        name: 'owner',
        trigger: () => c1.onOwnerChanged(owner2),
        expectedContext: owner2,
        revalidateCtx: owner2,
      ),
      (
        name: 'pagehide',
        trigger: () => c1.onPageHide(),
        expectedContext: owner2,
        revalidateCtx: owner2,
      ),
      (
        name: 'resume',
        trigger: () {
          c1.onPageHide();
          c1.onPageShow(persisted: true);
        },
        expectedContext: owner2,
        revalidateCtx: owner2,
      ),
    ];
    for (final ev in events) {
      final beforeSpawns = c1Spawns;
      ev.trigger();
      if (staleReply != null) capturedFirst?.replay(staleReply);
      final res = await c1.unlock(
        context: owner1,
        descriptor: descriptor,
        phrase: phrase,
      );
      staleChecksOk = staleChecksOk &&
          !c1.isUnlocked &&
          c1.requiresRevalidation &&
          c1.context == ev.expectedContext &&
          res.failure == VaultFailure.sessionInvalidated &&
          c1Spawns == beforeSpawns;
    }
    final beforeInvSpawns = c1Spawns;
    c1.onSessionInvalidated();
    if (staleReply != null) capturedFirst?.replay(staleReply);
    final resInv = await c1.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    c1.bindContext(owner1);
    final resAfterBind = await c1.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    staleChecksOk = staleChecksOk &&
        !c1.isUnlocked &&
        c1.requiresRevalidation &&
        resInv.failure == VaultFailure.sessionInvalidated &&
        resAfterBind.failure == VaultFailure.sessionInvalidated &&
        c1Spawns == beforeInvSpawns;

    scenarios['owner_epoch_and_stale_reply'] = staleChecksOk && !c1.isUnlocked;
    scenarios['stale_requests_blocked_until_revalidated'] = staleChecksOk;
  } finally {
    hooks.detach();
    c1.dispose();
  }

  // 1b. After revalidation: stale owner/epoch stay rejected while current succeeds.
  await _diag('s1b_after_revalidation_start');
  for (final scenarioName in const <String>[
    'after_revalidation_stale_owner',
    'after_revalidation_stale_epoch',
    'after_revalidation_current_control',
  ]) {
    var starts = 0;
    final cAfter = BrowserVaultController(
      workerFactory: () {
        starts++;
        return createBrowserVaultWorker(scriptUrl: '/vault_worker.js');
      },
    );
    try {
      cAfter.bindContext(owner1);
      final isOwner = scenarioName == 'after_revalidation_stale_owner';
      final active = isOwner ? owner2 : owner1Epoch2;
      if (isOwner) {
        cAfter.onOwnerChanged(owner2);
      } else {
        cAfter.onEpochChanged(owner1Epoch2);
      }
      cAfter.revalidate(active);
      final beforeGen = cAfter.generation;
      final isControl = scenarioName == 'after_revalidation_current_control';
      final res = await cAfter.unlock(
        context: isControl ? owner1Epoch2 : owner1,
        descriptor: descriptor,
        phrase: phrase,
      );
      if (isControl) {
        scenarios[scenarioName] = starts == 1 &&
            cAfter.context == active &&
            cAfter.generation > beforeGen &&
            cAfter.isUnlocked &&
            res.unlocked &&
            res.sessionRef != null;
      } else {
        final expectedFailure =
            isOwner ? VaultFailure.wrongOwner : VaultFailure.epochMismatch;
        scenarios[scenarioName] = starts == 0 &&
            cAfter.context == active &&
            cAfter.generation == beforeGen &&
            !cAfter.isUnlocked &&
            !res.unlocked &&
            res.failure == expectedFailure &&
            res.sessionRef == null;
      }
    } finally {
      cAfter.dispose();
    }
  }

  // 2. Dedupe + same-length reversed busy + wrong-phrase busy (1 active worker).
  await _diag('s2_dedupe_start');
  var c2Spawns = 0;
  final c2 = BrowserVaultController(
    workerFactory: () {
      c2Spawns++;
      return createBrowserVaultWorker(scriptUrl: '/vault_worker.js');
    },
  );
  try {
    final f1 =
        c2.unlock(context: owner1, descriptor: descriptor, phrase: phrase);
    final f2 = c2.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: '  ${kFixturePhrase.map((w) => w.toUpperCase()).join('   ')}  ',
    );
    final fBusySameLen = c2.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: sameLenReversedPhrase,
    );
    final fBusyWrong = c2.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: wrongPhrase,
    );
    final rBusySameLen = await fBusySameLen;
    final rBusyWrong = await fBusyWrong;
    final results = await Future.wait(<Future<VaultUnlockResult>>[f1, f2]);
    scenarios['dedupe_and_busy'] = results[0].unlocked &&
        results[1].unlocked &&
        results[1].deduplicated &&
        !rBusySameLen.unlocked &&
        rBusySameLen.failure == VaultFailure.busy &&
        rBusySameLen.sessionRef == null &&
        !rBusyWrong.unlocked &&
        rBusyWrong.failure == VaultFailure.busy &&
        rBusyWrong.sessionRef == null &&
        c2Spawns == 1 &&
        c2.peakActiveJobs == 1;
    metrics['peakActiveJobs'] = c2.peakActiveJobs;
    c2.lock();
  } finally {
    c2.dispose();
  }

  // 3. Rejections leave vault locked (no verifier, wrong owner, unsupported KDF/version, wrong phrase).
  await _diag('s3_rejections_start');
  final c3 = BrowserVaultController(
    workerFactory: () =>
        createBrowserVaultWorker(scriptUrl: '/vault_worker.js'),
  );
  try {
    final noVerifier = await c3.unlock(
      context: owner1,
      descriptor: const VaultDescriptor(owner: kFixtureOwner, verifier: null),
      phrase: phrase,
    );
    final wrongOwner = await c3.unlock(
      context: owner1,
      descriptor: const VaultDescriptor(
        owner: kFixtureOtherOwner,
        verifier: kFixtureProductionVerifier,
      ),
      phrase: phrase,
    );
    final lowKdf = await c3.unlock(
      context: owner1,
      descriptor: const VaultDescriptor(
        owner: kFixtureOwner,
        verifier: kFixtureProductionVerifier,
        kdf: VaultKdfProfile(
          kdf: 'argon2id',
          memory: 32,
          iterations: 1,
          parallelism: 1,
          encVersion: 1,
        ),
      ),
      phrase: phrase,
    );
    final highKdf = await c3.unlock(
      context: owner1,
      descriptor: const VaultDescriptor(
        owner: kFixtureOwner,
        verifier: kFixtureProductionVerifier,
        kdf: VaultKdfProfile(
          kdf: 'argon2id',
          memory: 131072,
          iterations: 3,
          parallelism: 1,
          encVersion: 1,
        ),
      ),
      phrase: phrase,
    );
    final badVersion = await c3.unlock(
      context: owner1,
      descriptor: const VaultDescriptor(
        owner: kFixtureOwner,
        verifier: kFixtureProductionVerifier,
        kdf: VaultKdfProfile(
          kdf: 'argon2id',
          memory: 65536,
          iterations: 3,
          parallelism: 1,
          encVersion: 2,
        ),
      ),
      phrase: phrase,
    );
    final wrongSw = Stopwatch()..start();
    final badPhrase = await c3.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: wrongPhrase,
    );
    wrongSw.stop();
    metrics['wrongPhraseElapsedMs'] = wrongSw.elapsedMilliseconds;

    scenarios['rejections_leave_locked'] = !c3.isUnlocked &&
        noVerifier.failure == VaultFailure.unverifiable &&
        wrongOwner.failure == VaultFailure.wrongOwner &&
        lowKdf.failure == VaultFailure.unsupportedKdf &&
        highKdf.failure == VaultFailure.unsupportedKdf &&
        badVersion.failure == VaultFailure.unsupportedVersion &&
        badPhrase.failure == VaultFailure.wrongPhrase;
  } finally {
    c3.dispose();
  }

  // 4. Deterministic cancel after worker reaches ready & receives unlock transfer.
  await _diag('s4_cancel_start');
  final cancelWorkers = <_CapturingWorkerClient>[];
  final c4 = BrowserVaultController(
    workerFactory: () {
      final w = _CapturingWorkerClient(
        createBrowserVaultWorker(scriptUrl: '/vault_worker.js'),
      );
      cancelWorkers.add(w);
      return w;
    },
  );
  try {
    final pending =
        c4.unlock(context: owner1, descriptor: descriptor, phrase: phrase);
    final firstCancelWorker = cancelWorkers.single;
    await firstCancelWorker.unlockDispatched.future
        .timeout(const Duration(seconds: 10));
    final cancelSw = Stopwatch()..start();
    c4.cancel();
    final terminatedSync = firstCancelWorker.terminated;
    final cancelled = await pending;
    cancelSw.stop();
    metrics['cancelSettleMs'] = cancelSw.elapsedMilliseconds;
    metrics['deterministicCancelDispatched'] =
        firstCancelWorker.unlockDispatched.isCompleted;

    // Delayed synthetic matching unlock reply after termination must be ignored.
    if (firstCancelWorker.lastJobId != null &&
        firstCancelWorker.lastGeneration != null &&
        firstCancelWorker.lastOwner != null &&
        firstCancelWorker.lastEpoch != null &&
        firstCancelWorker.lastSessionRef != null) {
      firstCancelWorker.replay(
        WorkerUnlockedReply(
          jobId: firstCancelWorker.lastJobId!,
          generation: firstCancelWorker.lastGeneration!,
          owner: firstCancelWorker.lastOwner!,
          epoch: firstCancelWorker.lastEpoch!,
          sessionRef: firstCancelWorker.lastSessionRef!,
        ),
      );
    }
    final ignoredLateReply = !c4.isUnlocked;

    final retry = await c4.unlock(
        context: owner1, descriptor: descriptor, phrase: phrase);
    final opened = await c4.openNote(
      encVersion: 1,
      payload: kFixtureProductionNotes.first.sealedPayload,
    );
    final sealedForCrossWorker = crossWorkerSealed;
    var crossWorkerOk = sealedForCrossWorker != null;
    if (sealedForCrossWorker != null) {
      final reopenedCross = await c4.openNote(
        encVersion: 1,
        payload: sealedForCrossWorker,
      );
      crossWorkerOk = reopenedCross.title == browserRoundtripNote.title &&
          reopenedCross.body == browserRoundtripNote.body &&
          reopenedCross.items.length == 1;
    }
    scenarios['cancel_and_retry'] = terminatedSync &&
        ignoredLateReply &&
        !cancelled.unlocked &&
        cancelled.failure == VaultFailure.cancelled &&
        retry.unlocked &&
        cancelWorkers.length == 2 &&
        _contentMatches(opened, kFixtureProductionNotes.first) &&
        crossWorkerOk &&
        c4.peakActiveJobs == 1;
  } finally {
    c4.dispose();
  }

  // 7. Missing worker (404) & malformed worker fail closed.
  final cMissing = BrowserVaultController(
    workerFactory: () =>
        createBrowserVaultWorker(scriptUrl: '/missing_worker.js'),
    readyTimeout: const Duration(seconds: 5),
  );
  try {
    final res = await cMissing.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    scenarios['missing_worker'] = !res.unlocked &&
        !cMissing.isUnlocked &&
        (res.failure == VaultFailure.workerFailed ||
            res.failure == VaultFailure.workerUnavailable ||
            res.failure == VaultFailure.workerTimeout);
  } finally {
    cMissing.dispose();
  }

  final cMalformed = BrowserVaultController(
    workerFactory: () =>
        createBrowserVaultWorker(scriptUrl: '/malformed_worker.js'),
    readyTimeout: const Duration(seconds: 5),
  );
  try {
    final res = await cMalformed.unlock(
      context: owner1,
      descriptor: descriptor,
      phrase: phrase,
    );
    scenarios['malformed_worker'] = !res.unlocked &&
        !cMalformed.isUnlocked &&
        res.failure == VaultFailure.workerMalformedReply;
  } finally {
    cMalformed.dispose();
  }

  // 8. Storage non-persistence and redaction audit.
  scenarios['storage_and_redaction_audit'] = await _isStorageClean();

  await _post('main', <String, Object?>{
    'scenarios': scenarios,
    'metrics': metrics,
  });
}

Future<void> main() async {
  try {
    final path = _pathname.toDart;
    await _diag('boot_$path');
    if (path == '/tab-a') {
      await _runTabA();
    } else if (path == '/tab-b') {
      await _runTabB();
    } else if (path == '/reopen') {
      await _runReopen();
    } else if (path == '/csp-blocked') {
      await _runCspBlocked();
    } else {
      await _runMain();
    }
  } on VaultException catch (e) {
    await _diag('fatal_VaultException_${e.code.name}');
    rethrow;
  } catch (e) {
    await _diag('fatal_${e.runtimeType}');
    rethrow;
  }
}

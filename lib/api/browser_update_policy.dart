import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

const _path = '/api/public/update-policy';
const _approvedDestination = 'https://atomic-notes-webapp-staging.vercel.app/';
const _bucketKey = 'atomic-notes.update-policy.bucket';
const _maxResponseBytes = 1024;
final _triplet = RegExp(r'[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}');
final _bucketPattern = RegExp(r'^(0|[1-9][0-9]?)$');

@JS('localStorage')
external _Storage get _storage;

extension type _Storage(JSObject _) implements JSObject {
  external String? getItem(String key);
  external void setItem(String key, String value);
}

@JS('fetch')
external JSPromise<_Response> _fetch(JSString input, JSObject options);

@JS('AbortSignal.timeout')
external JSObject _timeout(int milliseconds);

extension type _Response(JSObject _) implements JSObject {
  external int get status;
  external _Body? get body;
}

extension type _Body(JSObject _) implements JSObject {
  external _Reader getReader();
}

extension type _Reader(JSObject _) implements JSObject {
  external JSPromise<_Chunk> read();
  external JSPromise<JSAny?> cancel();
}

extension type _Chunk(JSObject _) implements JSObject {
  external bool get done;
  external JSUint8Array get value;
}

typedef RewardUpdateNotice = ({
  bool required,
  String version,
  String destination,
});

/// Anonymous, on-demand policy lookup. Only the cohort bucket is persisted.
final class BrowserUpdatePolicy {
  const BrowserUpdatePolicy({
    this.releaseVersion = const String.fromEnvironment(
      'ATOMIC_RELEASE_VERSION',
    ),
  });

  final String releaseVersion;

  bool get enabled => _isTriplet(releaseVersion);

  /// A current, unavailable or invalid policy leaves new rewards available.
  Future<RewardUpdateNotice?> check() async {
    if (!enabled) return null;
    try {
      final storage = _storage;
      final stored = storage.getItem(_bucketKey);
      final int bucket;
      if (stored != null && _bucketPattern.stringMatch(stored) == stored) {
        bucket = int.parse(stored);
      } else {
        bucket = Random.secure().nextInt(100);
        storage.setItem(_bucketKey, '$bucket');
      }
      final uri = Uri(
        path: _path,
        queryParameters: {
          'platform': 'web',
          'client_version': releaseVersion,
          'bucket': '$bucket',
        },
      );
      final response = await _fetch(
        uri.toString().toJS,
        {
          'method': 'GET',
          'credentials': 'omit',
          'mode': 'same-origin',
          'redirect': 'error',
          'cache': 'no-store',
          'referrerPolicy': 'no-referrer',
          'headers': {'Accept': 'application/json'},
          'signal': _timeout(3000),
        }.jsify()! as JSObject,
      ).toDart;
      final reader = response.body?.getReader();
      if (reader == null) return null;
      if (response.status != 200) {
        await reader.cancel().toDart;
        return null;
      }
      final bytes = BytesBuilder(copy: false);
      while (true) {
        final chunk = await reader.read().toDart;
        if (chunk.done) break;
        final value = chunk.value.toDart;
        if (bytes.length + value.length > _maxResponseBytes) {
          await reader.cancel().toDart;
          return null;
        }
        bytes.add(value);
      }
      return _notice(jsonDecode(utf8.decode(bytes.takeBytes())));
    } catch (_) {
      // Storage, timeouts, network failure and invalid bodies fail open.
      return null;
    }
  }

  RewardUpdateNotice? _notice(Object? value) {
    if (value is! Map<String, dynamic> || value.length != 3) return null;
    if (value
        case {
          'status': final String status,
          'release_version': final String version,
          'download_url': _approvedDestination,
        }
        when (status == 'optional' || status == 'required') &&
            _isTriplet(version) &&
            _versionKey(version).compareTo(_versionKey(releaseVersion)) > 0) {
      return (
        required: status == 'required',
        version: version,
        destination: _approvedDestination,
      );
    }
    return null;
  }
}

bool _isTriplet(String version) =>
    _triplet.matchAsPrefix(version)?.end == version.length;

String _versionKey(String version) =>
    version.split('.').map((part) => part.padLeft(5, '0')).join('.');

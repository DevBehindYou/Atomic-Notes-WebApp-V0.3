import 'dart:convert';
import 'dart:js_interop';

@JS('fetch')
external JSPromise<_Response> _fetch(JSString input, _Request options);

@JS('location.assign')
external void _navigate(JSString url);

@JS('AbortSignal.timeout')
external JSObject _timeout(int milliseconds);

extension type _Request._(JSObject _) implements JSObject {
  external factory _Request({
    String method,
    String credentials,
    String mode,
    String redirect,
    String cache,
    JSAny? headers,
    JSString? body,
    JSObject signal,
  });
}

extension type _Response(JSObject _) implements JSObject {
  external int get status;
  external JSPromise<JSString> text();
}

final class GatewayFailure implements Exception {
  const GatewayFailure(this.status, this.code,
      {this.noRowsCommitted = false,
      this.availableSlots,
      this.noteId,
      this.version});
  final int status;
  final String? code;
  final bool noRowsCommitted;
  final int? availableSlots;
  final String? noteId;
  final int? version;
  bool get invalidSession => status == 401 || code == 'owner_mismatch';
}

typedef PushReceipt = ({int status, Map<String, dynamic> data});

/// Only a same-origin request can carry the browser's HTTP-only session.
class GatewayClient {
  Future<String?> owner() async {
    try {
      final result = await _get('session');
      final owner = result['ownerId'];
      if (owner is! String ||
          !RegExp(
            r'^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$',
          ).hasMatch(owner)) {
        throw const FormatException('Invalid owner');
      }
      return owner;
    } on GatewayFailure catch (error) {
      if (error.status == 401) return null;
      rethrow;
    }
  }

  Future<void> beginLogin() async {
    final result = (await _request('login', method: 'POST', body: '{}')).data;
    final url = Uri.parse(result['url'] as String);
    if (url.scheme != 'https' ||
        url.host != 'accounts.google.com' ||
        url.userInfo.isNotEmpty ||
        url.port != 443 ||
        url.path != '/o/oauth2/v2/auth') {
      throw const FormatException('Unexpected Google sign-in URL');
    }
    _navigate(url.toString().toJS);
  }

  Future<Map<String, dynamic>> pull(String owner, int after) =>
      _get('notes/pull', {'owner': owner, 'after': '$after'});

  Future<PushReceipt> push(String owner, String immutableEnvelope) => _request(
        'notes/push',
        query: {'owner': owner},
        method: 'POST',
        body: immutableEnvelope,
        acceptPartialPush: true,
      );

  Future<void> logout(String owner) async {
    try {
      await _request(
        'logout',
        query: {'owner': owner},
        method: 'POST',
        body: '{}',
      );
    } on GatewayFailure catch (error) {
      if (error.status != 401) rethrow;
    }
  }

  Future<Map<String, dynamic>> _get(
    String path, [
    Map<String, String>? query,
  ]) async =>
      (await _request(path, query: query)).data;

  Future<PushReceipt> _request(
    String path, {
    String method = 'GET',
    Map<String, String>? query,
    String? body,
    bool acceptPartialPush = false,
  }) async {
    final uri = Uri(path: '/api/browser/$path', queryParameters: query);
    final response = await _fetch(
      uri.toString().toJS,
      _Request(
        method: method,
        credentials: 'same-origin',
        mode: 'same-origin',
        redirect: 'error',
        cache: 'no-store',
        headers: {
          'Accept': 'application/json',
          if (method == 'POST') 'X-Atomic-Client': 'web',
          if (body != null) 'Content-Type': 'application/json',
        }.jsify(),
        body: body?.toJS,
        signal: _timeout(45000),
      ),
    ).toDart;
    final raw = (await response.text().toDart).toDart;
    final status = response.status;
    Map<String, dynamic>? data;
    try {
      final value = jsonDecode(raw);
      if (value is Map<String, dynamic>) data = value;
    } on FormatException {
      // A platform error can be HTML. Keep its HTTP status.
    }
    if (status != 200 &&
        !(acceptPartialPush &&
            status == 502 &&
            data?['error'] == 'note_sync_failed' &&
            data?['results'] is List)) {
      final code = data?['error'];
      final slots = data?['availableSlots'];
      final noteId = data?['noteId'];
      final version = data?['version'];
      throw GatewayFailure(status, code is String ? code : null,
          noRowsCommitted: status == 409 &&
              code == 'note_limit_reached' &&
              data?['noRowsCommitted'] == true,
          availableSlots: slots is int && slots >= 0 ? slots : null,
          noteId: noteId is String ? noteId : null,
          version: version is int ? version : null);
    }
    if (data == null) throw const FormatException('Invalid API response');
    return (status: status, data: data);
  }
}

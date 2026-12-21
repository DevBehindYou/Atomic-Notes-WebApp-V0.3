part of 'gateway_client.dart';

enum RewardKind { welcome, retention, milestone, compensation, promotion }

typedef BrowserReward = ({
  String id,
  RewardKind kind,
  String title,
  int coins,
  String endsAt,
});

typedef RewardReceipt = ({
  String rewardId,
  String receiptId,
  int coins,
  String claimedAt,
});

final _rewardUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  caseSensitive: false,
);
final _utcTime = RegExp(
  r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|\+00:00)$',
);
final _invalidTitle = RegExp(r'[\p{Cc}\p{Cf}\u2028\u2029<>]', unicode: true);
final _rewardCode = RegExp(r'^[0-9a-f]{32}$');

String _rewardId(Object? value) {
  if (value is! String || !_rewardUuid.hasMatch(value)) {
    throw const FormatException('Invalid reward identifier');
  }
  return value;
}

int _coins(Object? value) {
  if (value is! int || value < 1 || value > 100) {
    throw const FormatException('Invalid reward amount');
  }
  return value;
}

String _timestamp(Object? value) {
  if (value is! String ||
      !_utcTime.hasMatch(value) ||
      DateTime.tryParse(value)?.toIso8601String().substring(0, 19) !=
          value.substring(0, 19)) {
    throw const FormatException('Invalid reward timestamp');
  }
  return value;
}

Map<String, String> _rewardQuery(String owner) {
  if (!_ownerId.hasMatch(owner)) throw const FormatException('Invalid owner');
  return {'owner': owner};
}

// Reuse notes' same-origin transport without expanding the sync interface.
extension BrowserRewards on GatewayClient {
  static bool isValidCode(String code) => _rewardCode.hasMatch(code);

  Future<List<BrowserReward>> listRewards(String owner) async {
    final data = await _get('rewards', _rewardQuery(owner));
    final rows = data['rewards'];
    if (rows is! List || rows.length > 20) {
      throw const FormatException('Invalid rewards');
    }
    final seen = <String>{};
    final rewards = <BrowserReward>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic>) {
        throw const FormatException('Invalid reward');
      }
      final id = _rewardId(row['id']);
      final title = row['title'];
      final kind = RewardKind.values.asNameMap()[row['kind']];
      if (!seen.add(id.toLowerCase()) ||
          kind == null ||
          title is! String ||
          title.trim().isEmpty ||
          title.length > 80 ||
          _invalidTitle.hasMatch(title)) {
        throw const FormatException('Invalid reward');
      }
      rewards.add((
        id: id,
        kind: kind,
        title: title,
        coins: _coins(row['coins']),
        endsAt: _timestamp(row['ends_at']),
      ));
    }
    return rewards;
  }

  Future<RewardReceipt> claimReward(String owner, String rewardId) async {
    final response = await _request(
      'rewards/claim',
      method: 'POST',
      query: _rewardQuery(owner),
      body: jsonEncode({'reward_id': _rewardId(rewardId)}),
    );
    return _receipt(response.data, expectedId: rewardId);
  }

  Future<RewardReceipt> redeemReward(String owner, String code) async {
    if (!isValidCode(code)) throw const FormatException('Invalid reward code');
    final query = _rewardQuery(owner);
    try {
      final response = await _request(
        'rewards/redeem',
        method: 'POST',
        query: query,
        body: jsonEncode({'code': code}),
      );
      if (response.data.length != 4) {
        throw const FormatException('Unexpected reward receipt');
      }
      return _receipt(response.data);
    } on GatewayFailure catch (error) {
      // Never propagate arbitrary response fields or echoed input.
      const known = {
        'invalid_request',
        'invalid_token',
        'operation_denied',
        'owner_mismatch',
        'reward_unavailable',
      };
      throw GatewayFailure(
          error.status, known.contains(error.code) ? error.code : null);
    } on FormatException {
      throw const FormatException('Invalid reward receipt');
    } catch (_) {
      throw const GatewayFailure(0, null);
    }
  }

  RewardReceipt _receipt(Map<String, dynamic> data, {String? expectedId}) {
    final id = _rewardId(data['reward_id']);
    if (expectedId != null && id.toLowerCase() != expectedId.toLowerCase()) {
      throw const FormatException('Unexpected reward receipt');
    }
    return (
      rewardId: expectedId ?? id,
      receiptId: _rewardId(data['receipt_id']),
      coins: _coins(data['coins']),
      claimedAt: _timestamp(data['claimed_at']),
    );
  }
}

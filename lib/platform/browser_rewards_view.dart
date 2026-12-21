import 'package:flutter/material.dart';

import '../api/gateway_client.dart';

/// Created only when the signed-in user opens Rewards. All data is transient.
class BrowserRewardsView extends StatefulWidget {
  const BrowserRewardsView({
    super.key,
    required this.gateway,
    required this.owner,
    required this.onBack,
    required this.onSessionChanged,
  });

  final GatewayClient gateway;
  final String owner;
  final VoidCallback onBack;
  final VoidCallback onSessionChanged;

  @override
  State<BrowserRewardsView> createState() => _BrowserRewardsViewState();
}

class _BrowserRewardsViewState extends State<BrowserRewardsView> {
  final _entry = TextEditingController();
  String? _retryCode;
  List<BrowserReward>? _rewards;
  bool _busy = false;
  String? _message;
  String? _retryId;

  bool get _retryPending => _retryId != null || _retryCode != null;

  @override
  void initState() {
    super.initState();
    _request();
  }

  @override
  void dispose() {
    _retryCode = null;
    _entry.dispose();
    super.dispose();
  }

  void _redeem() {
    if (_busy || _retryId != null) return;
    final code = _retryCode ??
        _entry.text.replaceAll(RegExp(r'[-\s]'), '').toLowerCase();
    if (!BrowserRewards.isValidCode(code)) {
      setState(() => _message = 'Enter 32 characters using 0–9 and A–F.');
      return;
    }
    _request(code: code);
  }

  Future<void> _request({BrowserReward? reward, String? code}) async {
    // Keep an unresolved receipt retrievable by replaying the original action.
    if (_busy ||
        (_retryId != null && reward?.id != _retryId) ||
        (_retryCode != null && code != _retryCode)) {
      return;
    }
    _entry.clear();
    setState(() {
      _busy = true;
      _message = null;
      _retryId = null;
      _retryCode = null;
      if (reward == null && code == null) _rewards = null;
    });
    try {
      if (code == null && reward == null) {
        final rewards = await widget.gateway.listRewards(widget.owner);
        if (mounted) _rewards = rewards;
        return;
      }
      final receipt = code != null
          ? await widget.gateway.redeemReward(widget.owner, code)
          : await widget.gateway.claimReward(widget.owner, reward!.id);
      if (!mounted) return;
      if (reward != null && receipt.coins != reward.coins) {
        throw const FormatException('Unexpected reward amount');
      }
      _rewards!.removeWhere(
          (row) => row.id.toLowerCase() == receipt.rewardId.toLowerCase());
      final action = code == null ? 'Claim' : 'Redemption';
      _message = '$action confirmed for ${receipt.coins} '
          '${receipt.coins == 1 ? "coin" : "coins"}.';
    } on GatewayFailure catch (error) {
      if (!mounted) return;
      if (error.invalidSession) {
        widget.onSessionChanged();
      } else if (error.status == 403 && error.code == 'operation_denied') {
        _rewards = null;
        _message = 'Rewards are unavailable for this account.';
      } else if (code != null &&
          error.status == 400 &&
          error.code == 'invalid_request') {
        _message = 'Check the reward code and try again.';
      } else if (error.status == 409 && error.code == 'reward_unavailable') {
        if (reward != null) _rewards!.remove(reward);
        _message = code == null
            ? 'This reward is no longer available.'
            : 'This code is unavailable.';
      } else {
        _failed(reward, code);
      }
    } catch (_) {
      if (mounted) _failed(reward, code);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _failed(BrowserReward? reward, String? code) {
    if (code != null) {
      // Keep only the canonical code for an explicit retry in this view.
      _retryCode = code;
      _message =
          'Could not confirm redemption. Retry the same code to check its receipt.';
      return;
    }
    _retryId = reward?.id;
    _message = reward == null
        ? 'Could not load rewards. Refresh to try again.'
        : 'Could not confirm the claim. Retry the same reward to check its receipt.';
  }

  @override
  Widget build(BuildContext context) {
    final rewards = _rewards;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onBack),
        title: const Text('Rewards'),
        actions: [
          IconButton(
            tooltip: 'Refresh rewards',
            onPressed: _busy || _retryPending ? null : () => _request(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_message case final message?)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Semantics(liveRegion: true, child: Text(message)),
                ),
              if (rewards != null && !_busy && _retryId == null) _redemption(),
              if (rewards != null && rewards.isEmpty)
                const Center(child: Text('No rewards available right now.')),
              for (final reward in rewards ?? const <BrowserReward>[])
                _card(reward),
            ],
          ),
        ),
      ),
    );
  }

  Widget _redemption() {
    if (_retryCode != null) {
      return Wrap(
        spacing: 8,
        children: [
          FilledButton(
              onPressed: _redeem, child: const Text('Retry redemption')),
          TextButton(
            onPressed: () => setState(() {
              _retryCode = null;
              _message = null;
            }),
            child: const Text('Discard code'),
          ),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _entry,
              obscureText: true,
              autofillHints: null,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(labelText: 'Reward code'),
              onSubmitted: (_) => _redeem(),
            ),
          ),
          const SizedBox(width: 12),
          FilledButton(onPressed: _redeem, child: const Text('Redeem')),
        ],
      ),
    );
  }

  Widget _card(BrowserReward reward) {
    final deadline = reward.endsAt.substring(0, 19).replaceFirst('T', ' ');
    final kind = reward.kind.name;
    final retrying = _retryId == reward.id;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(reward.title, style: Theme.of(context).textTheme.titleMedium),
            Text('${kind[0].toUpperCase()}${kind.substring(1)} · '
                '${reward.coins} ${reward.coins == 1 ? "coin" : "coins"}'),
            Text('Ends $deadline UTC'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: _busy || (_retryPending && !retrying)
                      ? null
                      : () => _request(reward: reward),
                  child: Text(retrying ? 'Retry claim' : 'Claim'),
                ),
                if (retrying)
                  TextButton(
                    onPressed: () => setState(() {
                      _retryId = null;
                      _message = 'Claim outcome unknown. Refresh to check rewards.';
                    }),
                    child: const Text('Stop retrying'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

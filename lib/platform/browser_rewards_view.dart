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
  List<BrowserReward>? _rewards;
  bool _busy = false;
  String? _message;
  String? _retryId;

  @override
  void initState() {
    super.initState();
    _request();
  }

  Future<void> _request([BrowserReward? reward]) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
      _retryId = null;
      if (reward == null) _rewards = null;
    });
    try {
      if (reward == null) {
        final rewards = await widget.gateway.listRewards(widget.owner);
        if (mounted) _rewards = rewards;
      } else {
        final receipt =
            await widget.gateway.claimReward(widget.owner, reward.id);
        if (!mounted) return;
        if (receipt.coins != reward.coins) {
          throw const FormatException('Unexpected reward amount');
        }
        _rewards!.remove(reward);
        _message = 'Claim confirmed for ${receipt.coins} '
            '${receipt.coins == 1 ? "coin" : "coins"}.';
      }
    } on GatewayFailure catch (error) {
      if (!mounted) return;
      if (error.invalidSession) {
        widget.onSessionChanged();
      } else if (error.status == 403 && error.code == 'operation_denied') {
        _rewards = null;
        _message = 'Rewards are unavailable for this account.';
      } else if (reward != null &&
          error.status == 409 &&
          error.code == 'reward_unavailable') {
        _rewards!.remove(reward);
        _message = 'This reward is no longer available.';
      } else {
        _failed(reward);
      }
    } catch (_) {
      if (mounted) _failed(reward);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _failed(BrowserReward? reward) {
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
            onPressed: _busy ? null : () => _request(),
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

  Widget _card(BrowserReward reward) {
    final deadline = reward.endsAt.substring(0, 19).replaceFirst('T', ' ');
    final kind = reward.kind.name;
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
            FilledButton(
              onPressed: _busy ? null : () => _request(reward),
              child: Text(_retryId == reward.id ? 'Retry claim' : 'Claim'),
            ),
          ],
        ),
      ),
    );
  }
}

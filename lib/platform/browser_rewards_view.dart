import 'package:flutter/material.dart';

import '../api/browser_update_policy.dart';
import '../api/gateway_client.dart';
import '../theme/app_tokens.dart';
import '../theme/editorial.dart';

/// Created only when the signed-in user opens Rewards. All data is transient.
class BrowserRewardsView extends StatefulWidget {
  const BrowserRewardsView({
    super.key,
    required this.gateway,
    required this.owner,
    required this.onBack,
    required this.onSessionChanged,
    this.updatePolicy = const BrowserUpdatePolicy(),
  });

  final GatewayClient gateway;
  final String owner;
  final VoidCallback onBack;
  final VoidCallback onSessionChanged;
  final BrowserUpdatePolicy updatePolicy;

  @override
  State<BrowserRewardsView> createState() => _BrowserRewardsViewState();
}

class _BrowserRewardsViewState extends State<BrowserRewardsView>
    with WidgetsBindingObserver {
  final _entry = TextEditingController();
  String? _retryCode;
  List<BrowserReward>? _rewards;
  Object? _operation;
  int _lifecycle = 0;
  bool _leaving = false;
  String? _message;
  String? _retryId;
  RewardUpdateNotice? _notice;

  bool get _busy => _operation != null;
  bool get _retryPending => _retryId != null || _retryCode != null;
  bool get _updateRequired => _notice?.required ?? false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _request();
  }

  @override
  void didUpdateWidget(BrowserRewardsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.owner == widget.owner &&
        identical(oldWidget.gateway, widget.gateway)) {
      return;
    }
    _operation = null;
    _leaving = false;
    _notice = null;
    _retryId = null;
    _retryCode = null;
    _request();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _lifecycle++;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _retryCode = null;
    _entry.dispose();
    super.dispose();
  }

  void _redeem() {
    if (_leaving || _busy || _retryId != null) return;
    final code = _retryCode ??
        _entry.text.replaceAll(RegExp(r'[-\s]'), '').toLowerCase();
    if (!BrowserRewards.isValidCode(code)) {
      setState(() => _message = 'Enter 32 characters using 0–9 and A–F.');
      return;
    }
    _request(code: code);
  }

  Future<void> _request({
    BrowserReward? reward,
    String? code,
    bool recheck = false,
  }) async {
    // Keep an unresolved receipt retrievable by replaying the original action.
    if (_leaving ||
        _busy ||
        (!recheck &&
            ((_retryId != null && reward?.id != _retryId) ||
                (_retryCode != null && code != _retryCode)))) {
      return;
    }
    final list = !recheck && code == null && reward == null;
    final admission = !list && !_retryPending;
    if (_updateRequired && admission && !recheck) return;
    final owner = widget.owner;
    final gateway = widget.gateway;
    final policy = widget.updatePolicy;
    final operation = Object();
    bool active() => mounted && identical(_operation, operation);
    setState(() => _operation = operation);
    try {
      if ((recheck || admission) && policy.enabled) {
        final lifecycle = _lifecycle;
        final notice = await policy.check();
        if (!active() || lifecycle != _lifecycle) return;
        setState(() => _notice = notice);
        if (_updateRequired) return;
      }
      if (recheck) return;
      _entry.clear();
      _message = null;
      _retryId = null;
      _retryCode = null;
      if (list) {
        _rewards = null;
        final rewards = await gateway.listRewards(owner);
        if (active()) _rewards = rewards;
        return;
      }
      final receipt = code != null
          ? await gateway.redeemReward(owner, code)
          : await gateway.claimReward(owner, reward!.id);
      if (!active()) return;
      if (reward != null && receipt.coins != reward.coins) {
        throw const FormatException('Unexpected reward amount');
      }
      _rewards!.removeWhere(
        (row) => row.id.toLowerCase() == receipt.rewardId.toLowerCase(),
      );
      final action = code == null ? 'Claim' : 'Redemption';
      _message = '$action confirmed for ${receipt.coins} '
          '${receipt.coins == 1 ? "coin" : "coins"}.';
    } on GatewayFailure catch (error) {
      if (!active()) return;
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
      if (active()) _failed(reward, code);
    } finally {
      if (active()) setState(() => _operation = null);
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
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: AppSpace.xxl + AppSpace.lg * textScale,
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(AppStroke.rule),
          child: HairRule(color: AppColors.ink),
        ),
        leading: BackButton(
          onPressed: () {
            _leaving = true;
            _operation = null;
            widget.onBack();
          },
        ),
        title: EditorialWorkspaceTitle(
          section: 'Atomic Notes / Account',
          title: 'Rewards',
          compact: MediaQuery.sizeOf(context).width < 420 && textScale > 1.25,
        ),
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
              if (_notice case final notice?) _updateNotice(notice),
              if (_message case final message?)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Semantics(liveRegion: true, child: Text(message)),
                ),
              if (rewards != null && !_busy && _retryId == null) _redemption(),
              if (rewards != null && rewards.isEmpty)
                const Center(child: Text('No rewards available right now.')),
              if (rewards?.isNotEmpty ?? false) ...[
                const SectionHeader('Available rewards'),
                const SizedBox(height: AppSpace.sm),
              ],
              for (final reward in rewards ?? const <BrowserReward>[])
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpace.sm),
                  child: _card(reward),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _updateNotice(RewardUpdateNotice notice) => Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (notice.required)
              Semantics(
                liveRegion: true,
                child: const Text(
                  'Update to use new rewards. Notes and recovery remain available.',
                ),
              ),
            Text('Version ${notice.version} available'),
            SelectableText(notice.destination),
            if (notice.required)
              TextButton(
                onPressed: _busy ? null : () => _request(recheck: true),
                child: const Text('Recheck update'),
              ),
          ],
        ),
      );

  Widget _redemption() {
    if (_retryCode != null) {
      return Wrap(
        spacing: 8,
        children: [
          FilledButton(
            onPressed: _redeem,
            child: const Text('Retry redemption'),
          ),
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
              enabled: !_updateRequired,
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
          FilledButton(
            onPressed: _updateRequired ? null : _redeem,
            child: const Text('Redeem'),
          ),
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
            Text(
              '${kind[0].toUpperCase()}${kind.substring(1)} · '
              '${reward.coins} ${reward.coins == 1 ? "coin" : "coins"}',
            ),
            Text('Ends $deadline UTC'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed:
                      _busy || ((_retryPending || _updateRequired) && !retrying)
                          ? null
                          : () => _request(reward: reward),
                  child: Text(retrying ? 'Retry claim' : 'Claim'),
                ),
                if (retrying)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() {
                              _retryId = null;
                              _message =
                                  'Claim outcome unknown. Refresh to check rewards.';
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

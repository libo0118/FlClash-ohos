import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class EasyTierDetailsPage extends ConsumerStatefulWidget {
  const EasyTierDetailsPage({super.key});

  @override
  ConsumerState<EasyTierDetailsPage> createState() =>
      _EasyTierDetailsPageState();
}

class _EasyTierDetailsPageState extends ConsumerState<EasyTierDetailsPage> {
  EasyTierStatus? _statusNotifier;

  @override
  void initState() {
    super.initState();
    runAfterFrame(() {
      if (!mounted) return;
      final notifier = ref.read(easyTierStatusProvider.notifier);
      _statusNotifier = notifier;
      notifier.enterForeground();
      unawaited(notifier.refresh(activate: false));
    });
  }

  @override
  void dispose() {
    _statusNotifier?.leaveForeground();
    _statusNotifier = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final monitor = ref.watch(easyTierStatusProvider);
    final notifier = ref.read(easyTierStatusProvider.notifier);
    return Scaffold(
      title: 'EasyTier',
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.refresh,
          tooltip: '刷新',
          onPressed: monitor.loading
              ? null
              : () => unawaited(notifier.refresh(activate: false)),
        ),
      ],
      body: Builder(
        builder: (context) => SingleChildScrollView(
          padding: const EdgeInsets.all(16).copyWith(
            top: context.contentTopPadding,
            bottom: 16 + context.bottomInset,
          ),
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1000),
              child: EasyTierDetailsBody(
                monitor: monitor,
                onRefresh: monitor.loading
                    ? null
                    : () => unawaited(notifier.refresh(activate: false)),
                onActivate: monitor.loading
                    ? null
                    : () => unawaited(notifier.refresh(activate: true)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class EasyTierDetailsBody extends StatelessWidget {
  final EasyTierMonitorState monitor;
  final VoidCallback? onRefresh;
  final VoidCallback? onActivate;

  const EasyTierDetailsBody({
    super.key,
    required this.monitor,
    this.onRefresh,
    this.onActivate,
  });

  @override
  Widget build(BuildContext context) {
    final nodes = monitor.snapshot.nodes;
    if (nodes.isEmpty) {
      return _buildEmptyState(context);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < nodes.length; i++) ...[
          if (i > 0) const SizedBox(height: 24),
          _EasyTierNodeSection(
            node: nodes[i],
            loading: monitor.loading,
            onRefresh: onRefresh,
            onActivate: onActivate,
          ),
        ],
      ],
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final secondaryStyle = AppTextStyle.subheadline
        .of(context)
        .copyWith(color: context.colorScheme.onSurfaceVariant);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          radius: AppCorner.xl,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '订阅未包含 EasyTier',
                  style: AppTextStyle.headline.of(context),
                ),
                const SizedBox(height: 8),
                Text(
                  monitor.rpcError ??
                      '在当前订阅 YAML 的 proxies 中声明 type: easytier 节点后，这里会自动展示节点状态与 P2P 连通性。',
                  style: secondaryStyle,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        generateSection(
          items: [
            ListItem(
              title: const Text('刷新状态'),
              trailing: monitor.loading
                  ? const ActivityIndicator(size: 18)
                  : const GlyphIcon(AppGlyphs.refresh, size: 18),
              onTap: onRefresh,
            ),
          ],
        ),
      ],
    );
  }
}

class _EasyTierNodeSection extends StatelessWidget {
  final EasyTierNodeStatus node;
  final bool loading;
  final VoidCallback? onRefresh;
  final VoidCallback? onActivate;

  const _EasyTierNodeSection({
    required this.node,
    required this.loading,
    this.onRefresh,
    this.onActivate,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildOverviewCard(context),
        const SizedBox(height: 16),
        generateSection(
          items: [
            ListItem(
              title: const Text('激活 / 检测 P2P'),
              subtitle: const Text('按需启动 EasyTier 并获取实时直连/中继快照'),
              trailing: loading
                  ? const ActivityIndicator(size: 18)
                  : const GlyphIcon(AppGlyphs.bolt, size: 18),
              onTap: onActivate,
            ),
            ListItem(
              title: const Text('刷新状态'),
              subtitle: const Text('仅读取当前运行态，不主动唤醒待命节点'),
              trailing: const GlyphIcon(AppGlyphs.refresh, size: 18),
              onTap: onRefresh,
            ),
          ],
        ),
        if (node.state == 'running') ...[
          const SizedBox(height: 20),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 12),
            child: Text(
              l10n.easyTierPeerCount(node.peers.length),
              style: AppTextStyle.headline.of(context),
            ),
          ),
          if (node.peers.isEmpty)
            Card(
              radius: AppCorner.xl,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  l10n.easyTierPeersEmpty,
                  style: AppTextStyle.subheadline
                      .of(context)
                      .copyWith(color: context.colorScheme.onSurfaceVariant),
                ),
              ),
            )
          else
            LayoutBuilder(
              builder: (context, constraints) => Wrap(
                spacing: 14,
                runSpacing: 14,
                children: [
                  for (final peer in node.peers)
                    SizedBox(
                      width: constraints.maxWidth >= 720
                          ? (constraints.maxWidth - 14) / 2
                          : constraints.maxWidth,
                      child: _EasyTierPeerCard(peer: peer),
                    ),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildOverviewCard(BuildContext context) {
    final l10n = context.appLocalizations;
    final scheme = context.colorScheme;
    final secondaryStyle = AppTextStyle.subheadline
        .of(context)
        .copyWith(color: scheme.onSurfaceVariant);
    final (badgeText, badgeBg, badgeFg) = switch (node.state) {
      'running' => (
        l10n.easyTierPeersRunning,
        scheme.successContainer,
        scheme.onSuccessContainer,
      ),
      'starting' => (
        l10n.easyTierPeersStarting,
        scheme.warningContainer,
        scheme.onWarningContainer,
      ),
      'failed' => (
        l10n.delayFailed,
        scheme.errorContainer,
        scheme.onErrorContainer,
      ),
      _ => (
        '待按需激活',
        context.raisedSurfaceLevel.colorOf(scheme),
        scheme.onSurfaceVariant,
      ),
    };
    return Card(
      radius: AppCorner.xl,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: SelectableText(
                    node.name,
                    style: AppTextStyle.title3.of(context, emphasized: true),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: ShapeDecoration(
                    color: badgeBg,
                    shape: AppShape.full,
                  ),
                  child: Text(
                    badgeText,
                    style: AppTextStyle.caption1
                        .of(context)
                        .copyWith(color: badgeFg),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              '*.${node.zone}'
              '${node.hostname.isNotEmpty ? ' · ${node.hostname}' : ''}',
              style: secondaryStyle,
            ),
            if (node.virtualIpv4 != null) ...[
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Divider(height: 1),
              ),
              Text(l10n.easyTierLocalIpv4, style: secondaryStyle),
              const SizedBox(height: 4),
              SelectableText(
                node.virtualIpv4!,
                style: AppTextStyle.title3.of(context).copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
            if (node.state == 'running') ...[
              const SizedBox(height: 12),
              _buildP2pSummaryRow(context),
            ],
            if (node.error != null) ...[
              const SizedBox(height: 10),
              SelectableText(
                node.error!,
                style: AppTextStyle.subheadline
                    .of(context)
                    .copyWith(color: scheme.error),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildP2pSummaryRow(BuildContext context) {
    final scheme = context.colorScheme;
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: ShapeDecoration(
            color: node.p2pCount > 0
                ? scheme.successContainer
                : context.raisedSurfaceLevel.colorOf(scheme),
            shape: AppShape.full,
          ),
          child: Text(
            'P2P 直连 ${node.p2pCount}',
            style: AppTextStyle.caption1.of(context).copyWith(
              color: node.p2pCount > 0
                  ? scheme.onSuccessContainer
                  : scheme.onSurfaceVariant,
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: ShapeDecoration(
            color: node.relayCount > 0
                ? scheme.warningContainer
                : context.raisedSurfaceLevel.colorOf(scheme),
            shape: AppShape.full,
          ),
          child: Text(
            '中继 ${node.relayCount}',
            style: AppTextStyle.caption1.of(context).copyWith(
              color: node.relayCount > 0
                  ? scheme.onWarningContainer
                  : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

class _EasyTierPeerCard extends StatelessWidget {
  final EasyTierPeerStatus peer;

  const _EasyTierPeerCard({required this.peer});

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final scheme = context.colorScheme;
    final delayText = peer.latencyMs != null ? '${peer.latencyMs} ms' : '—';
    final secondaryStyle = AppTextStyle.subheadline
        .of(context)
        .copyWith(color: scheme.onSurfaceVariant);
    return Card(
      radius: AppCorner.xl,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: SelectableText(
                    peer.hostname.isNotEmpty
                        ? peer.hostname
                        : (peer.ipv4 ?? l10n.unknown),
                    style: AppTextStyle.headline.of(context),
                  ),
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(l10n.delay, style: AppTextStyle.caption1.of(context)),
                    const SizedBox(height: 4),
                    Text(
                      delayText,
                      style: AppTextStyle.headline.of(context).copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 4),
            SelectableText(
              peer.ipv4 ?? l10n.easyTierPeerNoIpv4,
              style: secondaryStyle.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 12),
            _buildBadgesRow(context),
            if (peer.proxyCidrs.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                l10n.easyTierCidrs,
                style: AppTextStyle.caption1
                    .of(context)
                    .copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              SelectableText(
                peer.proxyCidrs.join(' · '),
                style: AppTextStyle.caption1.of(context).copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBadgesRow(BuildContext context) {
    final scheme = context.colorScheme;
    final direct = peer.isDirect;
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: ShapeDecoration(
            color: direct ? scheme.successContainer : scheme.warningContainer,
            shape: AppShape.full,
          ),
          child: Text(
            direct
                ? 'P2P 直连'
                : peer.cost > 0
                ? '中继 (cost=${peer.cost})'
                : '中继',
            style: AppTextStyle.caption1.of(context).copyWith(
              color: direct
                  ? scheme.onSuccessContainer
                  : scheme.onWarningContainer,
            ),
          ),
        ),
        for (final proto in peer.protocols)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: ShapeDecoration(
              color: context.raisedSurfaceLevel.colorOf(scheme),
              shape: AppShape.all(6),
            ),
            child: Text(
              proto.toUpperCase(),
              style: AppTextStyle.caption1
                  .of(context)
                  .copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
      ],
    );
  }
}

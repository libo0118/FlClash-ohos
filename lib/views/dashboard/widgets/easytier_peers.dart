import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/views/easytier/easytier.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';
import 'intranet_ip.dart' show copyToClipboard;

class EasyTierDashboardTile extends ConsumerStatefulWidget {
  const EasyTierDashboardTile({super.key});

  @override
  ConsumerState<EasyTierDashboardTile> createState() =>
      _EasyTierDashboardTileState();
}

class _EasyTierDashboardTileState extends ConsumerState<EasyTierDashboardTile>
    with WidgetsBindingObserver {
  EasyTierStatus? _statusNotifier;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    runAfterFrame(() {
      if (!mounted) return;
      final notifier = ref.read(easyTierStatusProvider.notifier);
      _statusNotifier = notifier;
      notifier.enterForeground();
      unawaited(notifier.refresh());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _statusNotifier?.onAppResumed();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _statusNotifier?.onAppPaused();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusNotifier?.leaveForeground();
    _statusNotifier = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final monitor = ref.watch(easyTierStatusProvider);
    final notifier = ref.read(easyTierStatusProvider.notifier);
    return EasyTierStatusCard(
      monitor: monitor,
      onRefresh: monitor.loading
          ? null
          : () => unawaited(notifier.refresh(activate: false)),
      onActivate: monitor.loading
          ? null
          : () => unawaited(notifier.refresh(activate: true)),
      onTap: () => unawaited(
        showNestedExtend<void>(
          context,
          builder: (_) => const EasyTierDetailsPage(),
        ).whenComplete(() {
          if (mounted) {
            unawaited(ref.read(easyTierStatusProvider.notifier).refresh());
          }
        }),
      ),
    );
  }
}

class EasyTierStatusCard extends StatelessWidget {
  final EasyTierMonitorState monitor;
  final VoidCallback? onRefresh;
  final VoidCallback? onActivate;
  final VoidCallback onTap;

  const EasyTierStatusCard({
    super.key,
    required this.monitor,
    required this.onTap,
    this.onRefresh,
    this.onActivate,
  });

  @override
  Widget build(BuildContext context) {
    final density = DashboardDensityScope.of(context);
    final scale = DashboardDensityScope.scaleOf(context);
    final mobile = !density.isDesktop;
    final node = monitor.primary;
    final figure = mobile
        ? (style: AppTextStyle.title1, top: 12.0)
        : density.isCompact
        ? (style: AppTextStyle.title2, top: 8.0)
        : (style: AppTextStyle.title2, top: 10.0);
    final style = DashboardText.figure(
      context,
      figure.style,
    ).copyWith(letterSpacing: 0);
    return DashboardCard(
      key: const ValueKey('easytier-dashboard-entry'),
      semanticLabel: 'EasyTier · ${_statusLabel(context, node)}',
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: mobile ? MainAxisSize.min : MainAxisSize.max,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.devices,
            title: 'EasyTier',
            chevron: true,
            trailing: _buildTrailingActions(context, node),
          ),
          SizedBox(height: figure.top),
          _buildPrimaryFigure(
            context,
            node: node,
            minHeight: figure.style.leading * scale,
            style: style,
          ),
          if (mobile) const SizedBox(height: 12) else const Spacer(),
          _buildFooterStatus(context, node),
        ],
      ),
    );
  }

  List<Widget> _buildTrailingActions(
    BuildContext context,
    EasyTierNodeStatus? node,
  ) {
    final l10n = context.appLocalizations;
    final canActivate =
        node != null && (node.state == 'idle' || node.state == 'failed');
    final ip = node?.state == 'running' ? node?.virtualIpv4 : null;
    return [
      if (ip != null)
        DashboardIconButton(
          glyph: AppGlyphs.copy,
          tooltip: l10n.copy,
          onPressed: () => copyToClipboard(context, ip),
        ),
      if (canActivate) ...[
        DashboardIconButton(
          glyph: AppGlyphs.refresh,
          tooltip: '刷新',
          onPressed: onRefresh,
        ),
        DashboardIconButton(
          glyph: AppGlyphs.bolt,
          tooltip: '激活检测',
          onPressed: onActivate,
        ),
      ] else
        DashboardIconButton(
          glyph: AppGlyphs.refresh,
          tooltip: '刷新',
          onPressed: onRefresh,
        ),
    ];
  }

  Widget _buildPrimaryFigure(
    BuildContext context, {
    required EasyTierNodeStatus? node,
    required double minHeight,
    required TextStyle style,
  }) {
    final loading = monitor.activating || node?.state == 'starting';
    final display = switch (node?.state) {
      'running' => node?.virtualIpv4 ?? '*.${node!.zone}',
      'idle' => '已休眠',
      _ => null,
    };
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: loading
            ? SkeletonText(width: 120, style: style)
            : display != null
            ? DashboardFitText(display, style: style)
            : Text(
                '—',
                style: style.copyWith(
                  color: context.colorScheme.onSurfaceVariant,
                ),
              ),
      ),
    );
  }

  Widget _buildFooterStatus(BuildContext context, EasyTierNodeStatus? node) {
    final scheme = context.colorScheme;
    if (node != null && node.state == 'running') {
      final hasP2p = node.p2pCount > 0;
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: RecordLabel(
          label: 'P2P 直连 ${node.p2pCount} · 中继 ${node.relayCount}',
          tone: hasP2p ? RecordTone.success : RecordTone.warning,
        ),
      );
    }
    final isError = node?.state == 'failed' || monitor.rpcError != null;
    return Text(
      _statusLabel(context, node),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: AppTextStyle.subheadline.of(context).copyWith(
        color: isError ? scheme.error : scheme.onSurfaceVariant,
      ),
    );
  }

  String _statusLabel(BuildContext context, EasyTierNodeStatus? node) {
    if (monitor.rpcError != null && node == null) {
      return monitor.rpcError!;
    }
    if (node == null) {
      return '订阅未包含 EasyTier';
    }
    return switch (node.state) {
      'idle' => '订阅已生效 · 访问内网自动唤醒',
      'starting' => context.appLocalizations.easyTierPeersStarting,
      'running' => 'P2P 直连 ${node.p2pCount} · 中继 ${node.relayCount}',
      'failed' => node.error ?? context.appLocalizations.delayFailed,
      _ => context.appLocalizations.unknown,
    };
  }
}

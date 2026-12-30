import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/views/dashboard/widgets/tailnet_hero.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class EasyTierDetailsPage extends ConsumerStatefulWidget {
  const EasyTierDetailsPage({super.key});

  @override
  ConsumerState<EasyTierDetailsPage> createState() =>
      _EasyTierDetailsPageState();
}

class _EasyTierDetailsPageState extends ConsumerState<EasyTierDetailsPage>
    with WidgetsBindingObserver {
  EasyTierStatus? _statusNotifier;
  late final ScrollController _scrollController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollController = sheetScrollController(context);
    runAfterFrame(() {
      if (!mounted) return;
      final notifier = ref.read(easyTierStatusProvider.notifier);
      _statusNotifier = notifier;
      notifier.enterForeground();
      unawaited(notifier.refresh(activate: false));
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
    _scrollController.dispose();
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
          isLoading: monitor.loading,
          onPressed: monitor.loading
              ? null
              : () => unawaited(notifier.refresh(activate: false)),
        ),
      ],
      body: EasyTierDetailsBody(
        monitor: monitor,
        scrollController: _scrollController,
        onRefresh: monitor.loading
            ? null
            : () => unawaited(notifier.refresh(activate: false)),
        onActivate: monitor.loading
            ? null
            : () => unawaited(notifier.refresh(activate: true)),
        onSleepNow: monitor.loading
            ? null
            : () => unawaited(notifier.sleepNow()),
      ),
    );
  }
}

class EasyTierDetailsBody extends StatelessWidget {
  const EasyTierDetailsBody({
    super.key,
    required this.monitor,
    this.scrollController,
    this.onRefresh,
    this.onActivate,
    this.onSleepNow,
  });

  final EasyTierMonitorState monitor;
  final ScrollController? scrollController;
  final VoidCallback? onRefresh;
  final VoidCallback? onActivate;
  final VoidCallback? onSleepNow;

  @override
  Widget build(BuildContext context) {
    final nodes = monitor.snapshot.nodes;
    final runningNodes = nodes.where((n) => n.state == 'running').toList();
    if (runningNodes.isEmpty) {
      return Column(
        children: [
          Expanded(
            child: _EasyTierPrompt(
              monitor: monitor,
              scrollController: scrollController,
              onRefresh: onRefresh,
              onActivate: onActivate,
            ),
          ),
          Padding(
            padding: context.listInsets.page(
              bottom: context.listInsets.margin + context.bottomInset,
            ),
            child: const _EasyTierIdleSection(last: true),
          ),
        ],
      );
    }
    final padding = context.listInsets.page(
      top: context.contentTopPadding,
      bottom: context.listInsets.margin + context.bottomInset,
    );
    return CustomScrollView(
      controller: scrollController,
      slivers: [
        SliverPadding(
          padding: padding,
          sliver: SliverMainAxisGroup(
            slivers: [
              for (var i = 0; i < runningNodes.length; i++) ...[
                if (i > 0)
                  const SliverToBoxAdapter(
                    child: SizedBox(height: infoSectionSpacing),
                  ),
                _EasyTierNodeSliver(
                  node: runningNodes[i],
                  lastNode: i == runningNodes.length - 1,
                  onSleepNow: onSleepNow,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _EasyTierPrompt extends StatelessWidget {
  const _EasyTierPrompt({
    required this.monitor,
    this.scrollController,
    this.onRefresh,
    this.onActivate,
  });

  final EasyTierMonitorState monitor;
  final ScrollController? scrollController;
  final VoidCallback? onRefresh;
  final VoidCallback? onActivate;

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final node = monitor.primary;
    final state = monitor.activating ? 'starting' : node?.state;
    final (scene, label, description, action) = switch (state) {
      'starting' => (
        TailnetPhase.connecting,
        l.easyTierPeersStarting,
        '正在连接 EasyTier 网络并探测 P2P 节点…',
        const ActivityIndicator() as Widget,
      ),
      'failed' => (
        TailnetPhase.failed,
        l.delayFailed,
        node?.error ?? monitor.rpcError ?? 'EasyTier 启动失败，请检查订阅配置或网络状态。',
        TonalButton(
          size: TonalButtonSize.bar,
          label: '重试激活',
          onPressed: onActivate,
        ),
      ),
      'idle' => (
        TailnetPhase.idle,
        '待按需激活',
        '订阅中的 ${node!.name}（*.${node.zone}）已就绪，休眠状态下零心跳与零内存占用，访问内网时自动唤醒。',
        TonalButton(
          size: TonalButtonSize.bar,
          label: '激活并检测 P2P',
          onPressed: onActivate,
        ),
      ),
      _ => (
        TailnetPhase.off,
        '订阅未包含 EasyTier',
        monitor.rpcError ??
            '在订阅 YAML 的 proxies 中声明 type: easytier 节点后，这里会自动展示节点与 P2P 状态。',
        TonalButton(
          size: TonalButtonSize.bar,
          label: '刷新状态',
          onPressed: onRefresh,
        ),
      ),
    };
    return Align(
      alignment: const Alignment(0, -0.2),
      child: SingleChildScrollView(
        controller: scrollController,
        padding: context.listInsets.page(
          top: context.contentTopPadding,
          bottom: context.listInsets.margin,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TailnetScene(
              phase: scene,
              ring: context.surfaceLevel.colorOf(context.colorScheme),
            ),
            const SizedBox(height: infoSectionSpacing),
            Text(
              label,
              textAlign: TextAlign.center,
              style: AppTextStyle.headline.of(context),
            ),
            const SizedBox(height: infoSectionContentGap),
            Text(
              description,
              textAlign: TextAlign.center,
              style: AppTextStyle.subheadline
                  .of(context)
                  .copyWith(color: context.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: infoSectionSpacing),
            action,
          ],
        ),
      ),
    );
  }
}

class _EasyTierNodeSliver extends ConsumerWidget {
  const _EasyTierNodeSliver({
    required this.node,
    required this.lastNode,
    this.onSleepNow,
  });

  final EasyTierNodeStatus node;
  final bool lastNode;
  final VoidCallback? onSleepNow;

  static int _comparePeers(EasyTierPeerStatus a, EasyTierPeerStatus b) {
    final la = a.latencyMs;
    final lb = b.latencyMs;
    if (la != null && lb != null && la != lb) return la.compareTo(lb);
    if (la != null && lb == null) return -1;
    if (la == null && lb != null) return 1;
    return a.hostname.toLowerCase().compareTo(b.hostname.toLowerCase());
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    final directPeers = node.peers.where((p) => p.isDirect).toList()
      ..sort(_comparePeers);
    final relayPeers = node.peers.where((p) => !p.isDirect).toList()
      ..sort(_comparePeers);
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(child: _EasyTierHeroCard(node: node)),
        if (node.peers.isEmpty)
          SliverToBoxAdapter(
            child: generateSection(
              title: l.meshDevices,
              items: [ListItem(title: Text(l.easyTierPeersEmpty))],
            ),
          )
        else ...[
          if (directPeers.isNotEmpty)
            generateSliverSection(
              title: 'P2P 直连 (${directPeers.length})',
              items: directPeers,
              itemBuilder: (peer) => _EasyTierPeerItem(peer: peer),
            ),
          if (relayPeers.isNotEmpty)
            generateSliverSection(
              title: '中继节点 (${relayPeers.length})',
              items: relayPeers,
              itemBuilder: (peer) => _EasyTierPeerItem(peer: peer),
            ),
        ],
        SliverToBoxAdapter(
          child: Column(
            children: [
              _EasyTierIdleSection(node: node, onSleepNow: onSleepNow),
              _EasyTierDeviceSection(node: node, last: lastNode),
            ],
          ),
        ),
      ],
    );
  }
}

class _EasyTierHeroCard extends ConsumerWidget {
  const _EasyTierHeroCard({required this.node});

  final EasyTierNodeStatus node;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = context.colorScheme;
    final l = context.appLocalizations;
    final gap = cardSpacingOf(context, ref.watch(viewModeProvider));
    final subtitle = switch (node.virtualIpv4) {
      final ipv4? when ipv4.isNotEmpty => '$ipv4 · *.${node.zone}',
      _ when node.name.isNotEmpty => '${node.name} · *.${node.zone}',
      _ => '*.${node.zone}',
    };
    return Card(
      shape: AppShape.all(AppCorner.listGroup),
      padding: LargeCardInsets.narrow,
      child: Column(
        spacing: LargeCardInsets.narrow.top,
        children: [
          Row(
            spacing: gap,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l.connected,
                      style: AppTextStyle.title2.of(context, emphasized: true),
                    ),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyle.subheadline
                          .of(context)
                          .copyWith(color: colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: TailnetScene(
                  phase: TailnetPhase.connected,
                  ring: context.raisedSurfaceLevel.colorOf(colorScheme),
                  flowing: node.p2pCount > 0,
                ),
              ),
            ],
          ),
          Row(
            spacing: gap,
            children: [
              Expanded(
                child: FigureCard(
                  dot: colorScheme.successFill,
                  label: 'P2P 直连',
                  figure: '${node.p2pCount}',
                ),
              ),
              Expanded(
                child: FigureCard(
                  dot: node.relayCount > 0
                      ? colorScheme.warningFill
                      : colorScheme.onSurfaceVariant,
                  label: '中继',
                  figure: '${node.relayCount}',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _EasyTierDeviceSection extends StatelessWidget {
  const _EasyTierDeviceSection({required this.node, this.last = false});

  final EasyTierNodeStatus node;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    Widget copyRow(String label, String value) => ListItem(
      title: Text(label),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: infoSectionContentGap,
        children: [
          Flexible(child: Text(value, style: context.listValueStyle.toTabular)),
          const GlyphIcon(AppGlyphs.copy, size: listBadgeGlyphSize),
        ],
      ),
      onTap: () => unawaited(dialogs.copy(value)),
    );
    return generateSection(
      title: l.tailnetThisDevice,
      last: last,
      items: [
        if (node.hostname.isNotEmpty) copyRow(l.deviceName, node.hostname),
        if (node.virtualIpv4 case final ipv4?) copyRow('IPv4', ipv4),
        copyRow(l.domain, '*.${node.zone}'),
      ],
    );
  }
}

class _EasyTierIdleSection extends ConsumerWidget {
  const _EasyTierIdleSection({
    this.node,
    this.onSleepNow,
    this.last = false,
  });

  final EasyTierNodeStatus? node;
  final VoidCallback? onSleepNow;
  final bool last;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final timeoutMinutes = ref.watch(
      vpnSettingProvider.select((state) => state.easyTierIdleTimeoutMinutes),
    );
    final runningNode = node;
    return generateSection(
      title: '休眠与省电',
      last: last,
      items: [
        ListItem<int>.options(
          title: const Text('自动休眠'),
          subtitle: Text(
            timeoutMinutes == 0
                ? '已关闭，保持后台心跳'
                : '无内网访问 $timeoutMinutes 分钟后休眠',
          ),
          options: easyTierIdleTimeoutChoices(timeoutMinutes),
          value: timeoutMinutes,
          textBuilder: formatEasyTierIdleTimeout,
          onChanged: (value) => unawaited(
            ref
                .read(easyTierStatusProvider.notifier)
                .updateIdleTimeoutMinutes(value),
          ),
        ),
        if (runningNode != null)
          ListItem(
            leading: const GlyphIcon(AppGlyphs.power),
            title: const Text('立即休眠'),
            subtitle: Text(_formatIdleSubtitle(runningNode)),
            onTap: onSleepNow,
          ),
      ],
    );
  }

  static String _formatIdleSubtitle(EasyTierNodeStatus node) {
    final idleSeconds = node.idleSeconds;
    if (idleSeconds == null) {
      return '停止后台心跳，下次访问自动唤醒';
    }
    if (idleSeconds < 60) {
      return '已空闲 $idleSeconds 秒，下次访问自动唤醒';
    }
    final mins = idleSeconds ~/ 60;
    final secs = idleSeconds % 60;
    final elapsed = secs == 0 ? '$mins 分' : '$mins 分 $secs 秒';
    return '已空闲 $elapsed，下次访问自动唤醒';
  }
}

class _EasyTierPeerItem extends StatelessWidget {
  const _EasyTierPeerItem({required this.peer});

  final EasyTierPeerStatus peer;

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final name = peer.hostname.isNotEmpty
        ? peer.hostname
        : (peer.ipv4 ?? l.unknown);
    final protos = peer.protocols.map((p) => p.toUpperCase()).join('/');
    final address = peer.ipv4 ?? l.easyTierPeerNoIpv4;
    final subtitle = protos.isNotEmpty ? '$address · $protos' : address;
    final badge = peer.latencyMs != null
        ? '${peer.latencyMs} ms'
        : peer.isDirect
        ? 'P2P'
        : peer.cost > 0
        ? 'cost=${peer.cost}'
        : '中继';
    return ListItem(
      leading: const GlyphIcon(AppGlyphs.computer),
      title: Text(name),
      subtitle: Text(subtitle),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: infoSectionContentGap,
        children: [
          Flexible(
            child: RecordLabel(
              label: badge,
              tone: peer.isDirect ? RecordTone.success : RecordTone.warning,
            ),
          ),
          const GlyphIcon(AppGlyphs.chevronForward),
        ],
      ),
      onTap: () => unawaited(
        showNestedSheet<void>(
          context,
          builder: (_) => _EasyTierPeerSheet(peer: peer),
        ),
      ),
    );
  }
}

class _EasyTierPeerSheet extends StatelessWidget {
  const _EasyTierPeerSheet({required this.peer});

  final EasyTierPeerStatus peer;

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final name = peer.hostname.isNotEmpty
        ? peer.hostname
        : (peer.ipv4 ?? l.unknown);
    final modeText = peer.isDirect
        ? 'P2P 直连'
        : peer.cost > 0
        ? '中继 (cost=${peer.cost})'
        : '中继';
    final protos = peer.protocols.map((p) => p.toUpperCase()).join(' / ');
    return DetailSheet(
      title: name,
      child: Builder(
        builder: (context) => SectionsView(
          children: [
            generateSection(
              last: true,
              items: [
                DetailRow.text(title: l.deviceName, value: name, copyable: true),
                DetailRow.text(
                  title: l.address,
                  value: peer.ipv4 ?? l.easyTierPeerNoIpv4,
                  copyable: peer.ipv4 != null,
                ),
                DetailRow.text(title: '连接方式', value: modeText),
                if (protos.isNotEmpty)
                  DetailRow.text(title: '隧道协议', value: protos),
                if (peer.latencyMs != null)
                  DetailRow.text(title: l.delay, value: '${peer.latencyMs} ms'),
                if (peer.proxyCidrs.isNotEmpty)
                  DetailRow.stacked(
                    title: l.subnetRoutes,
                    value: peer.proxyCidrs.join('\n'),
                    copyable: true,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

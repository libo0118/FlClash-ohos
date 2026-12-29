import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/easytier.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/config/easytier.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

String easyTierStatusText(BuildContext context, String status) {
  final l10n = context.appLocalizations;
  return switch (status) {
    'ready' => l10n.easyTierPeersRunning,
    'starting' => l10n.easyTierPeersStarting,
    'stale' => l10n.easyTierPeersStale,
    'unavailable' => l10n.easyTierPeersUnavailable,
    'stopped' => l10n.easyTierPeersStopped,
    _ => l10n.unknown,
  };
}

class EasyTierDetailsPage extends ConsumerStatefulWidget {
  const EasyTierDetailsPage({super.key});

  @override
  ConsumerState<EasyTierDetailsPage> createState() =>
      _EasyTierDetailsPageState();
}

class _EasyTierDetailsPageState extends ConsumerState<EasyTierDetailsPage> {
  bool _testing = false;
  String? _testSummary;

  Future<void> _testOutbound() async {
    if (_testing) return;
    final l10n = context.appLocalizations;
    setState(() {
      _testing = true;
      _testSummary = l10n.testingDelay;
    });
    try {
      final url = ref.read(patchClashConfigProvider).testUrl;
      final timeout = ref.read(appSettingProvider).delayTestTimeout;
      final result = await ref
          .read(coreHandlerProvider)
          .api
          .testDelay(easyTierProxyName, url: url, timeout: timeout);
      if (!mounted) return;
      final value = result.value;
      setState(() {
        _testSummary = value > 0 ? '$value ms' : l10n.delayFailed;
      });
    } catch (error) {
      if (!mounted) return;
      final secret = ref.read(appSettingProvider).easyTier.networkSecret;
      setState(() {
        _testSummary = redactEasyTierSecret(error.toString(), secret);
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final props = ref.watch(
      appSettingProvider.select((state) => state.easyTier),
    );
    final vpn = ref.watch(ohosVpnRunningProvider);
    final vpnRunning = vpn.isLoading || vpn.hasError ? null : vpn.value;
    return Scaffold(
      title: 'EasyTier',
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.settings,
          tooltip: context.appLocalizations.easyTierConfiguration,
          onPressed: () => BaseNavigator.push(context, const EasyTierPage()),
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
                props: props,
                vpnRunning: vpnRunning,
                testing: _testing,
                testSummary: _testSummary,
                onTest: props.enable && vpnRunning == true
                    ? _testOutbound
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class EasyTierDetailsBody extends StatelessWidget {
  final EasyTierProps props;
  final bool? vpnRunning;
  final bool testing;
  final String? testSummary;
  final VoidCallback? onTest;

  const EasyTierDetailsBody({
    super.key,
    required this.props,
    this.vpnRunning,
    this.testing = false,
    this.testSummary,
    this.onTest,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final zone = normalizeEasyTierZone(props.tldDnsZone);
    final status = !props.enable
        ? 'disabled'
        : switch (vpnRunning) {
            true => 'ready',
            false => 'stopped',
            null => 'unknown',
          };
    final live = props.enable && vpnRunning == true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildStatusCard(context, zone: zone, status: status, live: live),
        const SizedBox(height: 16),
        _buildConfigCard(context, zone: zone),
        if (props.enable) ...[
          const SizedBox(height: 16),
          generateSection(
            items: [
              ListItem(
                title: Text(l10n.delayTest),
                subtitle: Text(
                  testSummary ??
                      (live ? easyTierProxyName : l10n.easyTierPeersStoppedHint),
                ),
                trailing: testing
                    ? const ActivityIndicator(size: 18)
                    : const GlyphIcon(AppGlyphs.speed, size: 18),
                onTap: onTest,
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildStatusCard(
    BuildContext context, {
    required String zone,
    required String status,
    required bool live,
  }) {
    final l10n = context.appLocalizations;
    final secondaryStyle = AppTextStyle.subheadline
        .of(context)
        .copyWith(color: context.colorScheme.onSurfaceVariant);
    return Card(
      radius: AppCorner.xl,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n.easyTierNetworkName, style: secondaryStyle),
            const SizedBox(height: 4),
            SelectableText(
              props.networkName.isNotEmpty ? props.networkName : 'EasyTier',
              style: AppTextStyle.title3.of(context, emphasized: true),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                GlyphIcon(
                  live ? AppGlyphs.check : AppGlyphs.info,
                  size: 18,
                  color: live
                      ? context.colorScheme.success
                      : context.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    props.enable
                        ? easyTierStatusText(context, status)
                        : l10n.easyTierDashboardDisabled,
                    style: secondaryStyle,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'VPN · ${switch (vpnRunning) {
                true => l10n.connected,
                false => l10n.disconnected,
                null => l10n.unknown,
              }}',
              style: secondaryStyle,
            ),
            const SizedBox(height: 8),
            Text(
              props.enable
                  ? 'Concord native · *.$zone'
                  : l10n.easyTierPeersDisabledHint,
              style: secondaryStyle,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConfigCard(BuildContext context, {required String zone}) {
    final l10n = context.appLocalizations;
    return generateSection(
      items: [
        ListItem(
          title: Text(l10n.domain),
          subtitle: SelectableText('*.$zone'),
        ),
        ListItem(
          title: Text(l10n.hostname),
          subtitle: SelectableText(
            props.hostname.trim().isNotEmpty
                ? props.hostname.trim()
                : 'FlClash-ohos',
          ),
        ),
        ListItem(
          title: const Text('IPv4'),
          subtitle: SelectableText(
            props.ipv4.trim().isNotEmpty ? props.ipv4.trim() : 'DHCP',
          ),
        ),
        if (props.dialerProxy.trim().isNotEmpty)
          ListItem(
            title: Text(l10n.dialerProxy),
            subtitle: SelectableText(props.dialerProxy.trim()),
          ),
        ListItem(
          title: Text(l10n.easyTierPeerUrls),
          subtitle: SelectableText(
            props.peerUrls.isEmpty ? l10n.none : props.peerUrls.join('\n'),
          ),
        ),
        ListItem(
          title: Text(l10n.easyTierCidrs),
          subtitle: SelectableText(
            props.cidrs.isEmpty
                ? l10n.easyTierRoutesEmpty
                : props.cidrs.join('\n'),
          ),
        ),
      ],
    );
  }
}

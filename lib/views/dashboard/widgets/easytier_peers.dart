import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/easytier.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/config/easytier.dart';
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

class _EasyTierDashboardTileState extends ConsumerState<EasyTierDashboardTile> {
  var _pending = false;

  Future<void> _change(bool value) async {
    if (_pending) return;
    setState(() => _pending = true);
    try {
      await updateEasyTierSettings(context, ref, enable: value);
    } finally {
      if (mounted) setState(() => _pending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final vpn = ref.watch(ohosVpnRunningProvider);
    final props = ref.watch(
      appSettingProvider.select((state) => state.easyTier),
    );
    return EasyTierIpTile(
      props: props,
      enabled: props.enable,
      vpnRunning: vpn.isLoading || vpn.hasError ? null : vpn.value,
      pending: _pending,
      onChanged: _pending ? null : _change,
      onTap: () => BaseNavigator.push(context, const EasyTierDetailsPage()),
    );
  }
}

class EasyTierIpTile extends StatelessWidget {
  final EasyTierProps props;
  final bool enabled;
  final bool? vpnRunning;
  final bool pending;
  final VoidCallback onTap;
  final ValueChanged<bool>? onChanged;

  const EasyTierIpTile({
    super.key,
    required this.props,
    required this.enabled,
    required this.onTap,
    this.vpnRunning = true,
    this.pending = false,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final density = DashboardDensityScope.of(context);
    final scale = DashboardDensityScope.scaleOf(context);
    final mobile = !density.isDesktop;
    final status = switch (vpnRunning) {
      null => 'unknown',
      false => 'stopped',
      true => 'ready',
    };
    final displayValue = _displayValue(status);
    final subtitle = _subtitle(context, status);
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
      semanticLabel: 'EasyTier · $subtitle',
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: mobile ? MainAxisSize.min : MainAxisSize.max,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.devices,
            title: 'EasyTier',
            chevron: true,
            trailing: [
              DashboardIconButton(
                glyph: AppGlyphs.copy,
                tooltip: l10n.copy,
                onPressed: displayValue == null
                    ? null
                    : () => copyToClipboard(context, displayValue),
              ),
            ],
          ),
          SizedBox(height: figure.top),
          _buildAddressValue(
            context,
            minHeight: figure.style.leading * scale,
            value: displayValue,
            style: style,
          ),
          if (mobile) const SizedBox(height: 14) else const Spacer(),
          _buildStatusSwitch(context, density: density, subtitle: subtitle),
        ],
      ),
    );
  }

  String? _displayValue(String status) {
    if (!enabled || status != 'ready') return null;
    final staticIpv4 = props.ipv4.trim();
    if (staticIpv4.isNotEmpty) return staticIpv4.split('/').first;
    final zone = normalizeEasyTierZone(props.tldDnsZone);
    return '*.$zone';
  }

  String _subtitle(BuildContext context, String status) {
    final l10n = context.appLocalizations;
    if (pending) return l10n.loading;
    if (!enabled) return l10n.easyTierDashboardDisabled;
    return easyTierStatusText(context, status);
  }

  Widget _buildAddressValue(
    BuildContext context, {
    required double minHeight,
    required String? value,
    required TextStyle style,
  }) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: value != null
            ? DashboardFitText(value, style: style)
            : Text(
                '—',
                style: style.copyWith(
                  color: context.colorScheme.onSurfaceVariant,
                ),
              ),
      ),
    );
  }

  Widget _buildStatusSwitch(
    BuildContext context, {
    required DashboardDensity density,
    required String subtitle,
  }) {
    final l10n = context.appLocalizations;
    final row = density.isCompact
        ? (
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
            titleStart: 12.0,
            radius: 16.0,
            icon: 32.0,
          )
        : (
            padding: const EdgeInsets.fromLTRB(10, 10, 12, 10),
            titleStart: 14.0,
            radius: 20.0,
            icon: 38.0,
          );
    return LayoutBuilder(
      builder: (context, constraints) {
        final showIcon = DashboardSwitchRow.iconFits(
          context,
          width: constraints.maxWidth,
          iconSize: row.icon,
          padding: row.padding,
          titles: [l10n.status],
        );
        return DashboardSwitchRow(
          key: const ValueKey('easytier-dashboard-toggle'),
          glyph: AppGlyphs.devices,
          title: l10n.status,
          subtitle: subtitle,
          value: enabled,
          iconSize: row.icon,
          padding: showIcon
              ? row.padding
              : row.padding.copyWith(left: row.titleStart),
          radius: row.radius,
          showIcon: showIcon,
          onTap: onChanged == null ? null : () => onChanged!(!enabled),
          onChanged: onChanged,
        );
      },
    );
  }
}

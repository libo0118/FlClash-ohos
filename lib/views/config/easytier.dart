import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/easytier.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class EasyTierPage extends StatelessWidget {
  const EasyTierPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    title: context.appLocalizations.easyTierConfiguration,
    body: Builder(
      builder: (context) => ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16).copyWith(
          top: context.contentTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: const [EasyTierSettings()],
      ),
    ),
  );
}

Future<void> updateEasyTierSettings(
  BuildContext context,
  WidgetRef ref, {
  bool? enable,
  EasyTierProps Function(EasyTierProps current)? patch,
}) async {
  final l10n = context.appLocalizations;
  if (ref.read(isStartProvider)) {
    dialogs.showBanner(l10n.easyTierStopBeforeEditing);
    return;
  }
  var props = ref.read(appSettingProvider).easyTier;
  if (patch != null) {
    props = patch(props);
  } else if (enable == null || (enable && !isEasyTierConfigValid(props))) {
    final result = await showFormSheet<EasyTierProps>(
      context: context,
      builder: (_) => EasyTierConfigurationDialog(
        props: props.copyWith(enable: enable ?? props.enable),
      ),
    );
    if (result == null || !context.mounted) return;
    props = result;
  } else {
    props = props.copyWith(enable: enable);
  }
  if (props.enable) {
    ref
        .read(vpnSettingProvider.notifier)
        .update((state) => state.copyWith(enable: true));
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith(mode: Mode.rule));
  }
  final nextProps = props;
  ref
      .read(appSettingProvider.notifier)
      .update((state) => state.copyWith(easyTier: nextProps));
  ref.read(setupActionProvider.notifier).applyProfileDebounce(force: true);
}

class EasyTierSettings extends ConsumerWidget {
  const EasyTierSettings({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.appLocalizations;
    final props = ref.watch(
      appSettingProvider.select((state) => state.easyTier),
    );
    final zone = normalizeEasyTierZone(props.tldDnsZone);
    return Column(
      children: [
        generateSection(
          items: [
            ConfigToggleItem(
              title: (l) => 'EasyTier',
              selector: appSettingProvider.select(
                (state) => state.easyTier.enable,
              ),
              onChanged: (ref, value) =>
                  updateEasyTierSettings(context, ref, enable: value),
            ),
            ListItem(
              title: Text(l10n.easyTierConfiguration),
              subtitle: Text(
                props.networkName.isEmpty ? l10n.none : props.networkName,
              ),
              onTap: () => updateEasyTierSettings(context, ref),
            ),
          ],
          footer: l10n.easyTierDescription,
        ),
        generateSection(
          items: [
            ConfigToggleItem(
              title: (l) => 'Latency first',
              selector: appSettingProvider.select(
                (state) => state.easyTier.latencyFirst,
              ),
              onChanged: (ref, value) => updateEasyTierSettings(
                context,
                ref,
                patch: (p) => p.copyWith(latencyFirst: value),
              ),
            ),
            ConfigToggleItem(
              title: (l) => 'Disable P2P',
              selector: appSettingProvider.select(
                (state) => state.easyTier.disableP2p,
              ),
              onChanged: (ref, value) => updateEasyTierSettings(
                context,
                ref,
                patch: (p) => p.copyWith(disableP2p: value),
              ),
            ),
            ConfigToggleItem(
              title: (l) => 'Private mode',
              selector: appSettingProvider.select(
                (state) => state.easyTier.privateMode,
              ),
              onChanged: (ref, value) => updateEasyTierSettings(
                context,
                ref,
                patch: (p) => p.copyWith(privateMode: value),
              ),
            ),
          ],
        ),
        if (props.enable)
          generateSection(
            title: l10n.easyTierCidrs,
            items: [
              ListItem(
                title: Text(l10n.domain),
                subtitle: SelectableText('*.$zone'),
              ),
              if (props.dialerProxy.trim().isNotEmpty)
                ListItem(
                  title: Text(l10n.dialerProxy),
                  subtitle: SelectableText(props.dialerProxy.trim()),
                ),
              ListItem(
                title: SelectableText(
                  props.cidrs.isEmpty
                      ? l10n.easyTierRoutesEmpty
                      : props.cidrs.join('\n'),
                ),
              ),
            ],
          ),
      ],
    );
  }
}

class EasyTierConfigurationDialog extends StatefulWidget {
  final EasyTierProps props;

  const EasyTierConfigurationDialog({super.key, required this.props});

  @override
  State<EasyTierConfigurationDialog> createState() =>
      _EasyTierConfigurationDialogState();
}

class _EasyTierConfigurationDialogState
    extends State<EasyTierConfigurationDialog> {
  String? _error;
  late final TextEditingController _name;
  late final TextEditingController _secret;
  late final TextEditingController _peers;
  late final TextEditingController _cidrs;
  late final TextEditingController _hostname;
  late final TextEditingController _ipv4;
  late final TextEditingController _zone;
  late final TextEditingController _dialerProxy;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.props.networkName);
    _secret = TextEditingController(text: widget.props.networkSecret);
    _peers = TextEditingController(text: widget.props.peerUrls.join('\n'));
    _cidrs = TextEditingController(text: widget.props.cidrs.join('\n'));
    _hostname = TextEditingController(text: widget.props.hostname);
    _ipv4 = TextEditingController(text: widget.props.ipv4);
    _zone = TextEditingController(text: widget.props.tldDnsZone);
    _dialerProxy = TextEditingController(text: widget.props.dialerProxy);
  }

  @override
  void dispose() {
    _name.dispose();
    _secret.dispose();
    _peers.dispose();
    _cidrs.dispose();
    _hostname.dispose();
    _ipv4.dispose();
    _zone.dispose();
    _dialerProxy.dispose();
    super.dispose();
  }

  void _save() {
    final l10n = context.appLocalizations;
    final peers = splitEasyTierLines(_peers.text);
    final cidrs = splitEasyTierLines(_cidrs.text);
    final error = _name.text.trim().isEmpty
        ? l10n.emptyTip(l10n.easyTierNetworkName)
        : _secret.text.trim().isEmpty
        ? l10n.emptyTip(l10n.easyTierNetworkSecret)
        : peers.isEmpty || !peers.every(isEasyTierPeerUrl)
        ? l10n.easyTierInvalidPeers
        : !cidrs.every(isEasyTierCidr)
        ? l10n.easyTierInvalidCidrs
        : !isEasyTierIpv4Option(_ipv4.text)
        ? l10n.easyTierInvalidCidrs
        : !isEasyTierZoneValid(_zone.text)
        ? '${l10n.domain}: $defaultEasyTierZone'
        : null;
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(
      context,
      widget.props.copyWith(
        networkName: _name.text.trim(),
        networkSecret: _secret.text,
        peerUrls: peers,
        cidrs: cidrs,
        hostname: _hostname.text.trim(),
        ipv4: _ipv4.text.trim(),
        tldDnsZone: normalizeEasyTierZone(_zone.text),
        dialerProxy: _dialerProxy.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    return FormPage(
      title: l10n.easyTierConfiguration,
      onSave: _save,
      error: _error,
      children: [
        _buildIdentitySection(context),
        generateSection(
          title: l10n.easyTierPeerUrls,
          items: [
            ListItem(
              title: TextFormField(
                controller: _peers,
                autocorrect: false,
                maxLines: null,
                decoration: const InputDecoration.collapsed(
                  hintText:
                      'tcp://vpn.example.com:11010\nudp://vpn.example.com:11010',
                ),
              ),
            ),
          ],
          footer: 'Concord native EasyTier supports tcp:// and udp:// peers.',
        ),
        generateSection(
          title: l10n.easyTierCidrs,
          items: [
            ListItem(
              title: TextFormField(
                controller: _cidrs,
                autocorrect: false,
                maxLines: null,
                decoration: const InputDecoration.collapsed(
                  hintText: '10.144.144.0/24\n192.168.50.0/24',
                ),
              ),
            ),
          ],
        ),
        _buildAdvancedSection(context),
      ],
    );
  }

  Widget _buildIdentitySection(BuildContext context) {
    final l10n = context.appLocalizations;
    return generateSection(
      items: [
        FormRow(
          title: l10n.easyTierNetworkName,
          trailing: FormRowTextField(
            controller: _name,
            autocorrect: false,
            inputFormatters: TextInputLimits.limit(128),
            textInputAction: TextInputAction.next,
          ),
        ),
        FormRow(
          title: l10n.easyTierNetworkSecret,
          trailing: FormRowSecretTextField(
            controller: _secret,
            inputFormatters: TextInputLimits.limit(256),
            textInputAction: TextInputAction.next,
          ),
        ),
      ],
      footer: l10n.easyTierConfigureHint,
    );
  }

  Widget _buildAdvancedSection(BuildContext context) {
    final l10n = context.appLocalizations;
    return generateSection(
      items: [
        FormRow(
          title: l10n.hostname,
          trailing: FormRowTextField(
            controller: _hostname,
            autocorrect: false,
            hintText: 'FlClash-ohos',
            inputFormatters: TextInputLimits.limit(64),
            textInputAction: TextInputAction.next,
          ),
        ),
        FormRow(
          title: 'IPv4',
          trailing: FormRowTextField(
            controller: _ipv4,
            autocorrect: false,
            hintText: 'DHCP',
            inputFormatters: TextInputLimits.limit(32),
            textInputAction: TextInputAction.next,
          ),
        ),
        FormRow(
          title: l10n.domain,
          trailing: FormRowTextField(
            controller: _zone,
            autocorrect: false,
            hintText: defaultEasyTierZone,
            inputFormatters: TextInputLimits.limit(64),
            textInputAction: TextInputAction.next,
          ),
        ),
        FormRow(
          title: l10n.dialerProxy,
          trailing: FormRowTextField(
            controller: _dialerProxy,
            autocorrect: false,
            hintText: l10n.none,
            inputFormatters: TextInputLimits.limit(128),
            textInputAction: TextInputAction.done,
          ),
        ),
      ],
    );
  }
}

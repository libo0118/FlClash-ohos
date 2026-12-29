import 'package:fl_clash/common/easytier.dart';
import 'package:fl_clash/common/recipe.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('EasyTier native helpers', () {
    test('peer URL validation accepts only Concord tcp/udp with port', () {
      expect(isEasyTierPeerUrl('tcp://vpn.example.com:11010'), isTrue);
      expect(
        isEasyTierPeerUrl('udp://192.0.2.1:11010?peer-public-key=abc%2Bdef'),
        isTrue,
      );
      expect(isEasyTierPeerUrl('ws://vpn.example.com:11011'), isFalse);
      expect(isEasyTierPeerUrl('wss://vpn.example.com/ws'), isFalse);
      expect(isEasyTierPeerUrl('quic://vpn.example.com:11012'), isFalse);
      expect(isEasyTierPeerUrl('tcp://vpn.example.com'), isFalse);
      expect(isEasyTierPeerUrl('tcp://user:pass@vpn.example.com:11010'), isFalse);
    });

    test('zone and ipv4 option validation', () {
      expect(normalizeEasyTierZone(''), 'et.net');
      expect(normalizeEasyTierZone('.LAN.Example.'), 'lan.example');
      expect(isEasyTierZoneValid('et.net'), isTrue);
      expect(isEasyTierZoneValid('bad zone!'), isFalse);
      expect(isEasyTierIpv4Option(''), isTrue);
      expect(isEasyTierIpv4Option('10.144.144.10'), isTrue);
      expect(isEasyTierIpv4Option('10.144.144.10/24'), isTrue);
      expect(isEasyTierIpv4Option('10.144.144.10/33'), isFalse);
      expect(isEasyTierIpv4Option('fe80::1'), isFalse);
    });

    test('recipePatchOf emits native easytier proxy, DNS policy, and rules', () {
      final props = EasyTierProps(
        enable: true,
        networkName: 'office-net',
        networkSecret: 'top-secret',
        peerUrls: const ['tcp://vpn.example.com:11010'],
        cidrs: const ['10.144.144.0/24'],
        hostname: 'mate-phone',
        dialerProxy: 'DirectGroup',
        tldDnsZone: 'corp.et',
        latencyFirst: true,
      );
      final entries = recipePatchOf(
        PatchInputs(
          patchConfig: const PatchClashConfig(),
          appendSystemDns: false,
          defaultUA: 'FlClash',
          os: 'ohos',
          easyTier: props,
        ),
      );
      final proxyAppend = entries.firstWhere(
        (e) => e.op == PatchOp.append && e.path.length == 1 && e.path.first == 'proxies',
      );
      final proxy = (proxyAppend.value as List).single as Map<String, Object?>;
      expect(proxy['type'], 'easytier');
      expect(proxy['name'], easyTierProxyName);
      expect(proxy['udp'], isTrue);
      expect(proxy['no-listener'], isTrue);
      expect(proxy['network-name'], 'office-net');
      expect(proxy['network-secret'], 'top-secret');
      expect(proxy['hostname'], 'mate-phone');
      expect(proxy['dhcp'], isTrue);
      expect(proxy['dialer-proxy'], 'DirectGroup');
      expect(proxy['tld-dns-zone'], 'corp.et');
      expect(proxy['latency-first'], isTrue);

      final dnsMerge = entries.firstWhere(
        (e) =>
            e.op == PatchOp.merge &&
            e.path.length == 2 &&
            e.path[0] == 'dns' &&
            e.path[1] == 'nameserver-policy',
      );
      expect(
        dnsMerge.value,
        {'+.corp.et': 'easytier://$easyTierProxyName'},
      );

      final rulesPrepend = entries.firstWhere(
        (e) => e.op == PatchOp.prepend && e.path.length == 1 && e.path.first == 'rules',
      );
      expect(
        rulesPrepend.value,
        containsAllInOrder([
          'DOMAIN-SUFFIX,corp.et,$easyTierProxyName',
          'IP-CIDR,10.144.144.0/24,$easyTierProxyName,no-resolve',
        ]),
      );
    });

    test('VpnOptions carries boolean easyTierEnabled without credentials', () {
      const options = VpnOptions(
        enable: true,
        port: 7890,
        ipv6: false,
        dnsHijacking: true,
        accessControlProps: AccessControlProps(),
        allowBypass: true,
        systemProxy: false,
        bypassDomain: [],
        easyTierEnabled: true,
      );
      expect(options.effective.easyTierEnabled, isTrue);
      expect(options.toJson().containsKey('easyTier'), isFalse);
      expect(options.toJson()['easyTierEnabled'], isTrue);
    });
  });
}

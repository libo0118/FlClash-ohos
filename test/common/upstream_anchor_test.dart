import 'dart:convert';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/upstream_anchor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Upstream gateway anchor auto-direct', () {
    test('VpnProps defaults include home and office transparent gateways', () {
      const vpn = VpnProps();
      expect(vpn.autoDirectOnUpstreamGateway, isTrue);
      expect(
        vpn.upstreamGatewayAnchors,
        ['192.168.10.252:9090', '192.168.6.252:9090'],
      );
      final encoded = jsonDecode(jsonEncode(vpn)) as Map<String, dynamic>;
      final roundTrip = VpnProps.fromJson(encoded);
      expect(roundTrip, equals(vpn));
    });

    test('VpnOptions serializes anchor settings and desiredMode', () {
      const options = VpnOptions(
        enable: true,
        port: 7890,
        ipv6: false,
        dnsHijacking: true,
        accessControlProps: AccessControlProps(),
        allowBypass: true,
        systemProxy: false,
        bypassDomain: [],
        autoDirectOnUpstreamGateway: true,
        upstreamGatewayAnchors: ['192.168.10.252:9090'],
        desiredMode: 'rule',
      );
      final json = jsonDecode(jsonEncode(options)) as Map<String, dynamic>;
      expect(json['autoDirectOnUpstreamGateway'], isTrue);
      expect(json['upstreamGatewayAnchors'], ['192.168.10.252:9090']);
      expect(json['desiredMode'], 'rule');
      expect(VpnOptions.fromJson(json), equals(options));
    });

    test('UpstreamAnchorBypassState implements value equality and hashCode', () {
      const a = UpstreamAnchorBypassState(
        active: true,
        anchor: '192.168.10.252:9090',
      );
      const b = UpstreamAnchorBypassState(
        active: true,
        anchor: '192.168.10.252:9090',
      );
      const c = UpstreamAnchorBypassState(
        active: false,
        anchor: '',
      );
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
    });

    test('session-level direct override preserves persisted user mode', () {
      const persisted = PatchClashConfig(mode: Mode.rule);
      const bypass = UpstreamAnchorBypassState(
        active: true,
        anchor: '192.168.10.252:9090',
      );
      final effective = bypass.active
          ? persisted.copyWith(mode: Mode.direct)
          : persisted;
      expect(effective.mode, Mode.direct);
      expect(persisted.mode, Mode.rule);
    });
  });
}

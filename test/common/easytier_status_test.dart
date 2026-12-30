import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/manager/core_manager.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/easytier.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('EasyTierStatusSnapshot', () {
    test('parses empty nodes list', () {
      final snapshot = EasyTierStatusSnapshot.fromJson(const {'nodes': []});
      expect(snapshot.hasNodes, isFalse);
      expect(snapshot.primary, isNull);
    });

    test('parses idle node without activating', () {
      final snapshot = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'EasyTier',
            'state': 'idle',
            'zone': 'et.net',
            'virtualIpv4': null,
            'hostname': 'FlClash-ohos',
            'p2pCount': 0,
            'relayCount': 0,
            'error': null,
            'peers': const [],
          },
        ],
      });
      expect(snapshot.hasNodes, isTrue);
      final node = snapshot.primary!;
      expect(node.name, 'EasyTier');
      expect(node.state, 'idle');
      expect(node.virtualIpv4, isNull);
      expect(node.idleTimeoutSecs, 180);
      expect(node.idleSeconds, isNull);
      expect(node.peers, isEmpty);
    });

    test('parses running node with direct P2P and relay peers', () {
      final snapshot = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'EasyTier',
            'state': 'running',
            'zone': 'et.net',
            'virtualIpv4': '10.66.66.2',
            'hostname': 'FlClash-ohos',
            'p2pCount': 1,
            'relayCount': 1,
            'error': null,
            'peers': [
              {
                'hostname': 'fedora',
                'ipv4': '10.66.66.102',
                'connectionType': 'direct',
                'cost': 1,
                'latencyMs': 18,
                'protocols': ['udp'],
                'proxyCidrs': ['10.88.88.0/24', '192.168.10.0/24'],
              },
              {
                'hostname': 'office-gw',
                'ipv4': '10.66.66.103',
                'connectionType': 'relay',
                'cost': 2,
                'latencyMs': 42.6,
                'protocols': ['tcp'],
                'proxyCidrs': ['10.89.89.0/24'],
              },
            ],
          },
        ],
      });

      final node = snapshot.primary!;
      expect(node.state, 'running');
      expect(node.virtualIpv4, '10.66.66.2');
      expect(node.p2pCount, 1);
      expect(node.relayCount, 1);
      expect(node.peers, hasLength(2));

      final direct = node.peers[0];
      expect(direct.isDirect, isTrue);
      expect(direct.cost, 1);
      expect(direct.latencyMs, 18);
      expect(direct.protocols, ['udp']);
      expect(direct.proxyCidrs, ['10.88.88.0/24', '192.168.10.0/24']);

      final relay = node.peers[1];
      expect(relay.isDirect, isFalse);
      expect(relay.cost, 2);
      expect(relay.latencyMs, 43);
      expect(relay.protocols, ['tcp']);
      expect(relay.proxyCidrs, ['10.89.89.0/24']);

      final identicalCopy = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'EasyTier',
            'state': 'running',
            'zone': 'et.net',
            'virtualIpv4': '10.66.66.2',
            'hostname': 'FlClash-ohos',
            'p2pCount': 1,
            'relayCount': 1,
            'error': null,
            'peers': [
              {
                'hostname': 'fedora',
                'ipv4': '10.66.66.102',
                'connectionType': 'direct',
                'cost': 1,
                'latencyMs': 18,
                'protocols': ['udp'],
                'proxyCidrs': ['10.88.88.0/24', '192.168.10.0/24'],
              },
              {
                'hostname': 'office-gw',
                'ipv4': '10.66.66.103',
                'connectionType': 'relay',
                'cost': 2,
                'latencyMs': 42.6,
                'protocols': ['tcp'],
                'proxyCidrs': ['10.89.89.0/24'],
              },
            ],
          },
        ],
      });
      expect(snapshot, equals(identicalCopy));
      expect(snapshot.hashCode, equals(identicalCopy.hashCode));
    });

    test('parses failed node with error text', () {
      final snapshot = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'EasyTier',
            'state': 'failed',
            'zone': 'et.net',
            'virtualIpv4': null,
            'hostname': 'FlClash-ohos',
            'p2pCount': 0,
            'relayCount': 0,
            'error': 'libconcord_easytier.so failed to load',
            'peers': const [],
          },
        ],
      });
      final node = snapshot.primary!;
      expect(node.state, 'failed');
      expect(node.error, 'libconcord_easytier.so failed to load');
    });

    test('parses idleTimeoutSecs and idleSeconds with value equality', () {
      final running = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'EasyTier',
            'state': 'running',
            'zone': 'et.net',
            'virtualIpv4': '10.66.66.2',
            'hostname': 'FlClash-ohos',
            'p2pCount': 1,
            'relayCount': 0,
            'idleTimeoutSecs': 300,
            'idleSeconds': 42,
            'error': null,
            'peers': const [],
          },
        ],
      });
      final node = running.primary!;
      expect(node.idleTimeoutSecs, 300);
      expect(node.idleSeconds, 42);

      final differentIdle = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'EasyTier',
            'state': 'running',
            'zone': 'et.net',
            'virtualIpv4': '10.66.66.2',
            'hostname': 'FlClash-ohos',
            'p2pCount': 1,
            'relayCount': 0,
            'idleTimeoutSecs': 300,
            'idleSeconds': 43,
            'error': null,
            'peers': const [],
          },
        ],
      });
      expect(running, isNot(equals(differentIdle)));

      final disabled = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'EasyTier',
            'state': 'idle',
            'zone': 'et.net',
            'idleTimeoutSecs': 0,
            'peers': const [],
          },
        ],
      });
      expect(disabled.primary!.idleTimeoutSecs, 0);
      expect(disabled.primary!.idleSeconds, isNull);
    });

    test('formats EasyTier idle timeout options cleanly', () {
      expect(formatEasyTierIdleTimeout(0), '关闭');
      expect(formatEasyTierIdleTimeout(3), '3 分钟');
      expect(formatEasyTierIdleTimeout(10), '10 分钟');
      expect(easyTierIdleTimeoutChoices(3), easyTierIdleTimeoutOptions);
      expect(easyTierIdleTimeoutChoices(7), [7, ...easyTierIdleTimeoutOptions]);
    });

    test('computes one-shot foreground idle boundary refresh delay', () {
      final idleSnap = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {'name': 'et', 'state': 'idle', 'zone': 'et.net', 'idleTimeoutSecs': 180},
        ],
      });
      expect(computeNextEasyTierIdleRefreshDelay(idleSnap), isNull);

      final disabledSnap = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'et',
            'state': 'running',
            'zone': 'et.net',
            'idleTimeoutSecs': 0,
            'idleSeconds': 10,
          },
        ],
      });
      expect(computeNextEasyTierIdleRefreshDelay(disabledSnap), isNull);

      final runningSnap = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'et-1',
            'state': 'running',
            'zone': 'et.net',
            'idleTimeoutSecs': 180,
            'idleSeconds': 16,
          },
          {
            'name': 'et-2',
            'state': 'running',
            'zone': 'et.net',
            'idleTimeoutSecs': 60,
            'idleSeconds': 40,
          },
        ],
      });
      expect(
        computeNextEasyTierIdleRefreshDelay(runningSnap),
        const Duration(seconds: 22),
      );

      final overdueSnap = EasyTierStatusSnapshot.fromJson({
        'nodes': [
          {
            'name': 'et',
            'state': 'running',
            'zone': 'et.net',
            'idleTimeoutSecs': 60,
            'idleSeconds': 75,
          },
        ],
      });
      expect(
        computeNextEasyTierIdleRefreshDelay(overdueSnap),
        const Duration(seconds: 2),
      );
    });

    test('AppSettingProps ignores legacy easyTier key on deserialization', () {
      final settings = AppSettingProps.fromJson({
        'easyTier': {
          'enable': true,
          'networkName': 'legacy-net',
          'networkSecret': 'legacy-secret',
        },
      });
      expect(settings.toJson().containsKey('easyTier'), isFalse);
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
      expect(options.toJson()['easyTierEnabled'], isTrue);
    });
  });

  group('shouldSuppressCoreErrorBanner', () {
    test('suppresses EasyTier timeout and warning logs', () {
      expect(
        shouldSuppressCoreErrorBanner(
          '[EasyTier] failed to connect with socket e=timeout',
        ),
        isTrue,
      );
      expect(
        shouldSuppressCoreErrorBanner('  [EasyTier] some warning'),
        isTrue,
      );
    });

    test('keeps non-EasyTier errors and empty payloads unsuppressed', () {
      expect(shouldSuppressCoreErrorBanner('tun start failed'), isFalse);
      expect(shouldSuppressCoreErrorBanner(''), isFalse);
    });
  });
}

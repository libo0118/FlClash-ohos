import 'dart:io';

import 'package:fl_clash/common/easytier.dart';
import 'package:flutter/foundation.dart';
import 'package:riverpod/riverpod.dart';

class EasyTierPeer {
  final String peerId;
  final String hostname;
  final String? ipv4;
  final String connectionType;
  final double? latencyMs;
  final List<String> protocols;
  final List<String> connections;

  const EasyTierPeer({
    required this.peerId,
    required this.hostname,
    required this.ipv4,
    required this.connectionType,
    required this.latencyMs,
    this.protocols = const [],
    this.connections = const [],
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EasyTierPeer &&
          other.peerId == peerId &&
          other.hostname == hostname &&
          other.ipv4 == ipv4 &&
          other.connectionType == connectionType &&
          other.latencyMs == latencyMs &&
          listEquals(other.protocols, protocols) &&
          listEquals(other.connections, connections);

  @override
  int get hashCode => Object.hash(
    peerId,
    hostname,
    ipv4,
    connectionType,
    latencyMs,
    Object.hashAll(protocols),
    Object.hashAll(connections),
  );
}

class EasyTierRoutesState {
  final String? sessionId;
  final int revision;
  final String status;
  final List<String> activeCidrs;
  final List<String> blockedCidrs;
  final String peerStatus;
  final String? virtualIpv4;
  final List<EasyTierPeer> peers;

  EasyTierRoutesState({
    this.sessionId,
    this.revision = -1,
    this.status = 'stopped',
    Iterable<String> activeCidrs = const [],
    Iterable<String> blockedCidrs = const [],
    this.peerStatus = 'stopped',
    this.virtualIpv4,
    Iterable<EasyTierPeer> peers = const [],
  }) : activeCidrs = List.unmodifiable(activeCidrs),
       blockedCidrs = List.unmodifiable(blockedCidrs),
       peers = List.unmodifiable(peers);

  bool sameContent(EasyTierRoutesState other) =>
      status == other.status &&
      peerStatus == other.peerStatus &&
      virtualIpv4 == other.virtualIpv4 &&
      listEquals(activeCidrs, other.activeCidrs) &&
      listEquals(blockedCidrs, other.blockedCidrs) &&
      listEquals(peers, other.peers);
}

final easyTierRoutesProvider =
    NotifierProvider<EasyTierRoutes, EasyTierRoutesState>(EasyTierRoutes.new);

class EasyTierRoutes extends Notifier<EasyTierRoutesState> {
  static const _maxKnownRoutes = 512;
  final _knownCidrs = <String>{};
  final _retiredSessions = <String>{};

  @override
  EasyTierRoutesState build() => EasyTierRoutesState();

  bool applySnapshot(Map snapshot) {
    final sessionId = snapshot['sessionId'];
    final revision = snapshot['revision'];
    final status = snapshot['status'];
    final rawCidrs = snapshot['cidrs'];
    if (sessionId is! String ||
        sessionId.isEmpty ||
        sessionId.length > 128 ||
        sessionId.trim() != sessionId ||
        revision is! int ||
        revision < 0 ||
        revision > 0x1fffffffffffff ||
        status is! String ||
        !{'starting', 'ready', 'stopped'}.contains(status) ||
        rawCidrs is! List ||
        rawCidrs.length > 4096 ||
        rawCidrs.any((cidr) => cidr is! String || cidr.length > 256)) {
      return false;
    }
    if (_retiredSessions.contains(sessionId) ||
        (sessionId == state.sessionId &&
            (revision <= state.revision ||
                (state.status == 'stopped' && status != 'stopped')))) {
      return false;
    }
    final cidrs = rawCidrs
        .cast<String>()
        .map(normalizeEasyTierCidr)
        .whereType<String>()
        .toSet();
    final known = {..._knownCidrs, if (status == 'ready') ...cidrs};
    if (cidrs.length > _maxKnownRoutes || known.length > _maxKnownRoutes) {
      return false;
    }
    if (state.sessionId != null && sessionId != state.sessionId) {
      _retiredSessions.add(state.sessionId!);
    }
    _knownCidrs.addAll(known);
    final active = status == 'ready' ? cidrs : <String>{};
    final telemetry = _readTelemetry(snapshot, status);
    return _setState(
      EasyTierRoutesState(
        sessionId: sessionId,
        revision: revision,
        status: status,
        activeCidrs: active.toList()..sort(),
        blockedCidrs: _knownCidrs.difference(active).toList()..sort(),
        peerStatus: telemetry.peerStatus,
        virtualIpv4: telemetry.virtualIpv4,
        peers: telemetry.peers,
      ),
    );
  }

  bool markStopped() {
    return _setState(
      EasyTierRoutesState(
        sessionId: state.sessionId,
        revision: state.revision,
        blockedCidrs: _knownCidrs.toList()..sort(),
      ),
    );
  }

  bool reset() {
    if (state.sessionId != null) _retiredSessions.add(state.sessionId!);
    _knownCidrs.clear();
    return _setState(EasyTierRoutesState());
  }

  EasyTierRoutesState _readTelemetry(Map snapshot, String routeStatus) {
    if (routeStatus == 'stopped') return EasyTierRoutesState();
    final status = snapshot['peerStatus'];
    final rawPeers = snapshot['peers'];
    if (!{'starting', 'ready', 'unavailable'}.contains(status) ||
        rawPeers is! List ||
        rawPeers.length > 512) {
      return EasyTierRoutesState(peerStatus: 'unavailable');
    }
    final peers = <EasyTierPeer>[];
    final ids = <String>{};
    for (final raw in rawPeers) {
      final peer = _parsePeer(raw, ids);
      if (peer == null) return EasyTierRoutesState(peerStatus: 'unavailable');
      peers.add(peer);
    }
    if (snapshot['virtualIpv4'] != null &&
        _ipv4(snapshot['virtualIpv4']) == null) {
      return EasyTierRoutesState(peerStatus: 'unavailable');
    }
    return EasyTierRoutesState(
      peerStatus: status as String,
      virtualIpv4: _ipv4(snapshot['virtualIpv4']),
      peers: peers,
    );
  }

  EasyTierPeer? _parsePeer(Object? raw, Set<String> ids) {
    if (raw is! Map) return null;
    final id = raw['peerId'];
    final name = raw['hostname'];
    final type = raw['connectionType'];
    final protocols = raw['protocols'];
    final connections = raw['connections'] ?? const [];
    final latency = raw['latencyMs'];
    if (id is! String ||
        !RegExp(r'^\d{1,10}$').hasMatch(id) ||
        int.parse(id) > 0xffffffff ||
        !ids.add(id) ||
        name is! String ||
        name.length > 256 ||
        !{'direct', 'relay'}.contains(type) ||
        protocols is! List ||
        protocols.length > 16 ||
        protocols.any((value) => value is! String || value.length > 16) ||
        connections is! List ||
        connections.length > 4 ||
        connections.any((value) => value is! String || value.length > 160) ||
        (raw['ipv4'] != null && _ipv4(raw['ipv4']) == null)) {
      return null;
    }
    return EasyTierPeer(
      peerId: id,
      hostname: _sanitizeTelemetryText(name),
      ipv4: _ipv4(raw['ipv4']),
      connectionType: type as String,
      latencyMs:
          type == 'direct' && latency is num && latency.isFinite && latency > 0
          ? latency.toDouble()
          : null,
      protocols: List.unmodifiable(
        protocols
            .cast<String>()
            .where((value) => _allowedProtocols.contains(value.toLowerCase()))
            .map((value) => value.toUpperCase()),
      ),
      connections: type == 'direct'
          ? List.unmodifiable(
              connections.cast<String>().map(_sanitizeTelemetryText),
            )
          : const [],
    );
  }

  static const _allowedProtocols = {
    'tcp',
    'udp',
    'ws',
    'wss',
    'quic',
    'wg',
    'faketcp',
    'ring',
    'unix',
  };

  String _sanitizeTelemetryText(String value) =>
      value.replaceAll(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'), '');

  String? _ipv4(Object? value) {
    if (value is! String || !RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(value)) {
      return null;
    }
    final address = InternetAddress.tryParse(value);
    return address?.type == InternetAddressType.IPv4 ? address!.address : null;
  }

  bool _setState(EasyTierRoutesState next) {
    final routesChanged =
        !listEquals(state.activeCidrs, next.activeCidrs) ||
        !listEquals(state.blockedCidrs, next.blockedCidrs);
    if (!routesChanged && state.sameContent(next)) {
      return false;
    }
    state = next;
    return routesChanged;
  }
}

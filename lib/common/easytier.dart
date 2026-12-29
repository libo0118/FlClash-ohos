import 'dart:convert';

import 'package:fl_clash/models/models.dart';

const easyTierProxyName = '__FlClash_EasyTier__';
const defaultEasyTierZone = 'et.net';

String redactEasyTierSecret(String message, String secret) {
  if (secret.isEmpty) return message;
  final encoded = jsonEncode(secret);
  return message
      .replaceAll(encoded.substring(1, encoded.length - 1), '[已隐藏]')
      .replaceAll(secret, '[已隐藏]');
}

List<String> splitEasyTierLines(String value) => value
    .split(RegExp(r'[\s,;]+'))
    .where((item) => item.isNotEmpty)
    .toSet()
    .toList();

String normalizeEasyTierZone(String value) {
  final trimmed = value
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'^\.+|\.+$'), '');
  if (trimmed.isEmpty) return defaultEasyTierZone;
  final valid = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$',
  ).hasMatch(trimmed);
  return valid ? trimmed : defaultEasyTierZone;
}

bool isEasyTierZoneValid(String value) {
  final trimmed = value
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'^\.+|\.+$'), '');
  if (trimmed.isEmpty) return true;
  return RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$',
  ).hasMatch(trimmed);
}

/// Concord's native `libconcord_easytier` builds `tcp://` and `udp://` peer
/// transports (with optional `?peer-public-key=...` query parameters).
bool isEasyTierPeerUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      !const {'tcp', 'udp'}.contains(uri.scheme.toLowerCase()) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return false;
  }
  return uri.hasPort && uri.port > 0 && uri.port <= 65535;
}

bool _isValidIpv4Address(String host) {
  final octets = host.split('.');
  if (octets.length != 4) return false;
  for (final octet in octets) {
    if (!RegExp(r'^(0|[1-9][0-9]{0,2})$').hasMatch(octet)) return false;
    if (int.parse(octet) > 255) return false;
  }
  return true;
}

/// Empty means DHCP; otherwise accepts an IPv4 address or IPv4/prefix.
bool isEasyTierIpv4Option(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return true;
  final parts = trimmed.split('/');
  if (parts.length > 2 || !_isValidIpv4Address(parts[0])) return false;
  if (parts.length == 2) {
    return RegExp(r'^([1-9]|[12][0-9]|3[0-2])$').hasMatch(parts[1]);
  }
  return true;
}

({int address, int prefix})? _parseEasyTierCidr(String value) {
  final parts = value.split('/');
  if (parts.length != 2) return null;
  if (!RegExp(r'^([1-9]|[12][0-9]|3[0-2])$').hasMatch(parts[1])) return null;
  final octets = parts[0].split('.');
  if (octets.length != 4) return null;
  var address = 0;
  for (final octet in octets) {
    if (!RegExp(r'^(0|[1-9][0-9]{0,2})$').hasMatch(octet)) return null;
    final number = int.parse(octet);
    if (number > 255) return null;
    address = (address << 8) | number;
  }
  return (address: address, prefix: int.parse(parts[1]));
}

String? normalizeEasyTierCidr(String value) {
  final parsed = _parseEasyTierCidr(value.trim());
  if (parsed == null) return null;
  final mask = (0xffffffff << (32 - parsed.prefix)) & 0xffffffff;
  final address = parsed.address & mask;
  final cidr =
      '${(address >> 24) & 255}.${(address >> 16) & 255}.'
      '${(address >> 8) & 255}.${address & 255}/${parsed.prefix}';
  return isEasyTierCidr(cidr) ? cidr : null;
}

bool isEasyTierCidr(String value) {
  final parsed = _parseEasyTierCidr(value);
  if (parsed == null) return false;
  final address = parsed.address;
  final prefix = parsed.prefix;
  final mask = (0xffffffff << (32 - prefix)) & 0xffffffff;
  if ((address & mask) != address) return false;
  final end = address | (0xffffffff ^ mask);
  final privateRange =
      (address >= 0x0a000000 && end <= 0x0affffff) ||
      (address >= 0xac100000 && end <= 0xac1fffff) ||
      (address >= 0xc0a80000 && end <= 0xc0a8ffff) ||
      (address >= 0x64400000 && end <= 0x647fffff);
  // The system VPN owns 172.19.0.0/30, including its DNS endpoint.
  return privateRange && !(address <= 0xac130003 && end >= 0xac130000);
}

bool isEasyTierConfigValid(EasyTierProps props) =>
    props.networkName.trim().isNotEmpty &&
    props.networkSecret.trim().isNotEmpty &&
    props.peerUrls.isNotEmpty &&
    props.peerUrls.every(isEasyTierPeerUrl) &&
    props.cidrs.every(isEasyTierCidr) &&
    isEasyTierIpv4Option(props.ipv4) &&
    isEasyTierZoneValid(props.tldDnsZone);

({List<String> active, List<String> blocked}) resolveEasyTierCidrs(
  EasyTierProps props, {
  Iterable<String> learnedCidrs = const [],
  Iterable<String> blockedCidrs = const [],
}) {
  final learned =
      learnedCidrs
          .map(normalizeEasyTierCidr)
          .whereType<String>()
          .toSet()
          .toList()
        ..sort();
  final active = {...props.cidrs, ...learned}.toList()..sort();
  final activeSet = active.toSet();
  final blocked =
      blockedCidrs
          .map(normalizeEasyTierCidr)
          .whereType<String>()
          .where((cidr) => !activeSet.contains(cidr))
          .toSet()
          .toList()
        ..sort();
  return (active: active, blocked: blocked);
}

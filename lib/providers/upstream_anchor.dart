import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:flutter/foundation.dart';
import 'package:riverpod/riverpod.dart';

@immutable
class UpstreamAnchorBypassState {
  final bool active;
  final String anchor;

  const UpstreamAnchorBypassState({this.active = false, this.anchor = ''});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UpstreamAnchorBypassState &&
          other.active == active &&
          other.anchor == anchor;

  @override
  int get hashCode => Object.hash(active, anchor);

  @override
  String toString() =>
      'UpstreamAnchorBypassState(active: $active, anchor: $anchor)';
}

final upstreamAnchorBypassProvider =
    NotifierProvider<UpstreamAnchorBypass, UpstreamAnchorBypassState>(
      UpstreamAnchorBypass.new,
    );

/// Mirrors HarmonyOS `VpnExtAbility`'s upstream transparent-gateway anchor
/// auto-direct state into Flutter without mutating persisted user settings.
class UpstreamAnchorBypass extends Notifier<UpstreamAnchorBypassState> {
  StreamSubscription<({bool active, String anchor})>? _subscription;

  @override
  UpstreamAnchorBypassState build() {
    if (system.isOhos) {
      _subscription = service?.anchorBypassStream.listen((event) {
        if (!ref.mounted) return;
        _setState(event.active, event.anchor);
      });
      ref.onDispose(() {
        unawaited(_subscription?.cancel());
        _subscription = null;
      });
      unawaited(syncFromService());
    }
    return const UpstreamAnchorBypassState();
  }

  void _setState(bool active, String anchor) {
    final next = UpstreamAnchorBypassState(
      active: active,
      anchor: active ? anchor : '',
    );
    if (state != next) {
      state = next;
    }
  }

  Future<void> syncFromService() async {
    if (!system.isOhos) return;
    final svc = service;
    if (svc == null) return;
    try {
      final current = await svc.getAnchorBypassState();
      if (!ref.mounted) return;
      _setState(current.active, current.anchor);
    } catch (_) {}
  }

  Future<void> pauseForCurrentNetwork() async {
    if (!system.isOhos) return;
    _setState(false, '');
    final svc = service;
    if (svc == null) return;
    try {
      await svc.pauseAnchorBypass();
    } catch (_) {}
  }
}

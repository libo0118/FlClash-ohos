import 'dart:async';
import 'dart:math' as math;

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/upstream_anchor.dart';
import 'package:flutter/foundation.dart';
import 'package:riverpod/riverpod.dart';

const easyTierIdleTimeoutOptions = [1, 3, 5, 10, 15, 30, 0];

List<int> easyTierIdleTimeoutChoices(int current) =>
    easyTierIdleTimeoutOptions.contains(current)
    ? easyTierIdleTimeoutOptions
    : [current, ...easyTierIdleTimeoutOptions];

String formatEasyTierIdleTimeout(int minutes) => switch (minutes) {
  0 => '关闭',
  _ => '$minutes 分钟',
};

/// Computes a single one-shot foreground delay aligned with the earliest
/// expected Concord EasyTier idle auto-sleep boundary, avoiding periodic
/// polling while still flipping Dashboard/Details promptly on auto-sleep.
Duration? computeNextEasyTierIdleRefreshDelay(EasyTierStatusSnapshot snapshot) {
  int? earliestSecs;
  for (final node in snapshot.nodes) {
    if (node.state != 'running' || node.idleTimeoutSecs <= 0) {
      continue;
    }
    final idle = (node.idleSeconds ?? 0).clamp(0, node.idleTimeoutSecs);
    final remaining = math.max(0, node.idleTimeoutSecs - idle) + 2;
    if (earliestSecs == null || remaining < earliestSecs) {
      earliestSecs = remaining;
    }
  }
  return earliestSecs == null ? null : Duration(seconds: earliestSecs);
}

@immutable
class EasyTierMonitorState {
  final EasyTierStatusSnapshot snapshot;
  final bool loading;
  final bool activating;
  final String? rpcError;
  final DateTime? updatedAt;

  const EasyTierMonitorState({
    this.snapshot = const EasyTierStatusSnapshot(),
    this.loading = false,
    this.activating = false,
    this.rpcError,
    this.updatedAt,
  });

  bool get hasNodes => snapshot.hasNodes;

  EasyTierNodeStatus? get primary => snapshot.primary;

  EasyTierMonitorState copyWith({
    EasyTierStatusSnapshot? snapshot,
    bool? loading,
    bool? activating,
    String? rpcError,
    bool clearError = false,
    DateTime? updatedAt,
  }) {
    return EasyTierMonitorState(
      snapshot: snapshot ?? this.snapshot,
      loading: loading ?? this.loading,
      activating: activating ?? this.activating,
      rpcError: clearError ? null : (rpcError ?? this.rpcError),
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

final easyTierStatusProvider =
    NotifierProvider<EasyTierStatus, EasyTierMonitorState>(EasyTierStatus.new);

/// On-demand, zero-background-polling EasyTier status monitor backed by
/// Concord's `easytier.status` RPC.
class EasyTierStatus extends Notifier<EasyTierMonitorState> {
  static const _followUpDelays = [
    Duration(milliseconds: 1500),
    Duration(milliseconds: 3000),
    Duration(milliseconds: 5000),
    Duration(milliseconds: 7000),
  ];

  int _foregroundWatchers = 0;
  bool _appPaused = false;
  DateTime? _lastResumeRefreshAt;
  int _followUpAttempt = 0;
  bool _activateFollowUp = false;
  Timer? _followUpTimer;
  Timer? _idleBoundaryTimer;
  Timer? _deferredRefreshTimer;
  Future<void>? _inFlight;

  @override
  EasyTierMonitorState build() {
    ref.onDispose(_cancelAllTimers);
    ref.listen(currentProfileIdProvider, (prev, next) {
      if (prev != next) {
        _cancelAllTimers();
        state = const EasyTierMonitorState();
      }
    });
    ref.listen(upstreamAnchorBypassProvider, (prev, next) {
      if (prev != next) {
        _scheduleDeferredRefresh(const Duration(milliseconds: 600));
      }
    });
    ref.listen(coreStatusProvider, (prev, next) {
      if (prev != next && next == CoreStatus.connected) {
        _scheduleDeferredRefresh(const Duration(milliseconds: 400));
      }
    });
    ref.listen(runTimeProvider, (prev, next) {
      if ((prev != null) != (next != null)) {
        _scheduleDeferredRefresh(const Duration(milliseconds: 500));
      }
    });
    return const EasyTierMonitorState();
  }

  void enterForeground() {
    _foregroundWatchers++;
  }

  void leaveForeground() {
    if (_foregroundWatchers > 0) _foregroundWatchers--;
    if (_foregroundWatchers == 0) {
      _cancelAllTimers();
    }
  }

  void onAppResumed() {
    _appPaused = false;
    if (_foregroundWatchers <= 0) return;
    final now = DateTime.now();
    final last = _lastResumeRefreshAt;
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    _lastResumeRefreshAt = now;
    unawaited(refresh(activate: false));
  }

  void onAppPaused() {
    _appPaused = true;
    _cancelAllTimers();
  }

  void _cancelFollowUp() {
    _followUpTimer?.cancel();
    _followUpTimer = null;
    _followUpAttempt = 0;
    _activateFollowUp = false;
  }

  void _cancelAllTimers() {
    _cancelFollowUp();
    _idleBoundaryTimer?.cancel();
    _idleBoundaryTimer = null;
    _deferredRefreshTimer?.cancel();
    _deferredRefreshTimer = null;
  }

  void _scheduleDeferredRefresh(Duration delay) {
    if (_foregroundWatchers <= 0 || _appPaused) return;
    _deferredRefreshTimer?.cancel();
    _deferredRefreshTimer = Timer(delay, () {
      _deferredRefreshTimer = null;
      if (!ref.mounted || _foregroundWatchers <= 0 || _appPaused) return;
      unawaited(refresh(activate: false));
    });
  }

  void _scheduleIdleBoundaryRefresh(EasyTierStatusSnapshot snapshot) {
    _idleBoundaryTimer?.cancel();
    _idleBoundaryTimer = null;
    if (_foregroundWatchers <= 0 || _appPaused) return;
    final delay = computeNextEasyTierIdleRefreshDelay(snapshot);
    if (delay == null) return;
    _idleBoundaryTimer = Timer(delay, () {
      _idleBoundaryTimer = null;
      if (!ref.mounted || _foregroundWatchers <= 0 || _appPaused) return;
      unawaited(refresh(activate: false));
    });
  }

  Future<void> refresh({
    bool activate = false,
    bool sleep = false,
    int? idleTimeoutSecs,
  }) {
    if (activate || sleep) {
      _cancelFollowUp();
    }
    final isPassive = !activate && !sleep && idleTimeoutSecs == null;
    final active = _inFlight;
    if (active != null && isPassive) {
      return active;
    }
    final task = _runRefresh(
      activate: activate,
      sleep: sleep,
      idleTimeoutSecs: idleTimeoutSecs,
    );
    _inFlight = task;
    return task.whenComplete(() {
      if (identical(_inFlight, task)) {
        _inFlight = null;
      }
    });
  }

  Future<void> sleepNow() => refresh(sleep: true);

  Future<void> updateIdleTimeoutMinutes(int minutes) async {
    final normalized = minutes < 0 ? 0 : minutes;
    ref
        .read(vpnSettingProvider.notifier)
        .update((s) => s.copyWith(easyTierIdleTimeoutMinutes: normalized));
    try {
      final snapshot = await ref
          .read(coreHandlerProvider)
          .api
          .getEasyTierStatus(activate: false, idleTimeoutSecs: normalized * 60);
      if (!ref.mounted) return;
      state = EasyTierMonitorState(
        snapshot: snapshot,
        loading: false,
        activating: false,
        updatedAt: DateTime.now(),
      );
      _scheduleIdleBoundaryRefresh(snapshot);
    } catch (_) {
      // Setting is already persisted in vpnSettingProvider and will be
      // applied by the core when the VPN service starts.
    }
  }

  Future<void> _runRefresh({
    required bool activate,
    required bool sleep,
    int? idleTimeoutSecs,
  }) async {
    state = state.copyWith(
      loading: true,
      activating: !sleep && (activate || state.activating),
      clearError: true,
    );
    try {
      final snapshot = await ref
          .read(coreHandlerProvider)
          .api
          .getEasyTierStatus(
            activate: activate,
            sleep: sleep,
            idleTimeoutSecs: idleTimeoutSecs,
          );
      if (!ref.mounted) return;
      state = EasyTierMonitorState(
        snapshot: snapshot,
        loading: false,
        activating: false,
        updatedAt: DateTime.now(),
      );
      if (sleep) {
        _cancelFollowUp();
        _idleBoundaryTimer?.cancel();
        _idleBoundaryTimer = null;
      } else {
        _maybeScheduleStartingFollowUp(snapshot, initiatedByActivate: activate);
        _scheduleIdleBoundaryRefresh(snapshot);
      }
    } catch (error) {
      if (!ref.mounted) return;
      _cancelAllTimers();
      state = state.copyWith(
        loading: false,
        activating: false,
        rpcError: error.toString(),
      );
    }
  }

  void _maybeScheduleStartingFollowUp(
    EasyTierStatusSnapshot snapshot, {
    required bool initiatedByActivate,
  }) {
    if (_foregroundWatchers <= 0 || _appPaused) {
      _cancelFollowUp();
      return;
    }
    if (initiatedByActivate) {
      _followUpAttempt = 0;
      _activateFollowUp = true;
    }
    final anyStarting = snapshot.nodes.any((node) => node.state == 'starting');
    final needsP2pConvergence =
        _activateFollowUp &&
        snapshot.nodes.any(
          (node) =>
              node.state == 'running' &&
              (node.relayCount > 0 || node.peers.isEmpty),
        );
    if (!anyStarting && !needsP2pConvergence) {
      _cancelFollowUp();
      return;
    }
    if (_followUpAttempt >= _followUpDelays.length) {
      _cancelFollowUp();
      return;
    }
    final delay = _followUpDelays[_followUpAttempt++];
    _followUpTimer?.cancel();
    _followUpTimer = Timer(delay, () {
      _followUpTimer = null;
      if (!ref.mounted || _foregroundWatchers <= 0) return;
      unawaited(refresh(activate: false));
    });
  }
}

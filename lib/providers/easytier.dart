import 'dart:async';

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:flutter/foundation.dart';
import 'package:riverpod/riverpod.dart';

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
  int _followUpAttempt = 0;
  bool _activateFollowUp = false;
  Timer? _followUpTimer;
  Future<void>? _inFlight;

  @override
  EasyTierMonitorState build() {
    ref.onDispose(_cancelFollowUp);
    ref.listen(currentProfileIdProvider, (prev, next) {
      if (prev != next) {
        _cancelFollowUp();
        state = const EasyTierMonitorState();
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
      _cancelFollowUp();
    }
  }

  void _cancelFollowUp() {
    _followUpTimer?.cancel();
    _followUpTimer = null;
    _followUpAttempt = 0;
    _activateFollowUp = false;
  }

  Future<void> refresh({bool activate = false}) {
    if (activate) {
      _cancelFollowUp();
    }
    final active = _inFlight;
    if (active != null && !activate) {
      return active;
    }
    final task = _runRefresh(activate: activate);
    _inFlight = task;
    return task.whenComplete(() {
      if (identical(_inFlight, task)) {
        _inFlight = null;
      }
    });
  }

  Future<void> _runRefresh({required bool activate}) async {
    state = state.copyWith(
      loading: true,
      activating: activate || state.activating,
      clearError: true,
    );
    try {
      final snapshot = await ref
          .read(coreHandlerProvider)
          .api
          .getEasyTierStatus(activate: activate);
      if (!ref.mounted) return;
      state = EasyTierMonitorState(
        snapshot: snapshot,
        loading: false,
        activating: false,
        updatedAt: DateTime.now(),
      );
      _maybeScheduleStartingFollowUp(snapshot, initiatedByActivate: activate);
    } catch (error) {
      if (!ref.mounted) return;
      _cancelFollowUp();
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
    if (_foregroundWatchers <= 0) {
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

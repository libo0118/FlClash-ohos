part of '../action.dart';

mixin _SetupEasyTier on _$SetupAction {
  RunLedger get _runs;
  Future<bool> applyProfile({bool silence, bool force});

  late final ProfileUpdateQueue _easyTierProfileUpdates = ProfileUpdateQueue(
    canRefresh: () =>
        system.isOhos &&
        _runs.preparing == null &&
        ref.read(isStartProvider) &&
        ref.read(initProvider) &&
        !ref.read(isDeveloperBuildProvider) &&
        ref.read(appSettingProvider).easyTier.enable,
    refresh: () async {
      await applyProfile(silence: true);
    },
    onError: (error, stack) {
      final message = redactEasyTierSecret(
        error.toString(),
        ref.read(appSettingProvider).easyTier.networkSecret,
      );
      ref
          .read(logsProvider.notifier)
          .add(
            Log.app(
              '[EasyTier] route refresh failed: $message',
            ).copyWith(logLevel: LogLevel.warning),
          );
    },
  );

  bool get _isEasyTierActive =>
      system.isOhos &&
      !ref.read(isDeveloperBuildProvider) &&
      ref.read(appSettingProvider).easyTier.enable;

  void refreshEasyTierRoutes() => _easyTierProfileUpdates.requestRefresh();

  void resumeEasyTierRouteRefresh() => _easyTierProfileUpdates.resumeRefresh();

  void disposeEasyTierQueue() => _easyTierProfileUpdates.dispose();
}

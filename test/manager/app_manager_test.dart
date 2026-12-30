import 'package:fl_clash/manager/app_manager.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _SpyImageCache extends ImageCache {
  int clearCalls = 0;
  int clearLiveImagesCalls = 0;

  @override
  void clear() {
    clearCalls++;
    super.clear();
  }

  @override
  void clearLiveImages() {
    clearLiveImagesCalls++;
    super.clearLiveImages();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('configureOhosImageCache tightens limits only on OHOS', () {
    final cache = _SpyImageCache()
      ..maximumSize = 1000
      ..maximumSizeBytes = 100 << 20;

    configureOhosImageCache(isOhos: false, imageCache: cache);
    expect(cache.maximumSize, 1000);
    expect(cache.maximumSizeBytes, 100 << 20);

    configureOhosImageCache(isOhos: true, imageCache: cache);
    expect(cache.maximumSize, ohosImageCacheMaxEntries);
    expect(cache.maximumSizeBytes, ohosImageCacheMaxBytes);
  });

  test('shouldClearOhosImageCache triggers only when hidden or paused', () {
    expect(shouldClearOhosImageCache(AppLifecycleState.hidden), isTrue);
    expect(shouldClearOhosImageCache(AppLifecycleState.paused), isTrue);
    expect(shouldClearOhosImageCache(AppLifecycleState.resumed), isFalse);
    expect(shouldClearOhosImageCache(AppLifecycleState.inactive), isFalse);
    expect(shouldClearOhosImageCache(AppLifecycleState.detached), isFalse);
  });

  test('clearOhosImageCache clears cached and live images only on OHOS', () {
    final cache = _SpyImageCache();

    clearOhosImageCache(isOhos: false, imageCache: cache);
    expect(cache.clearCalls, 0);
    expect(cache.clearLiveImagesCalls, 0);

    clearOhosImageCache(isOhos: true, imageCache: cache);
    expect(cache.clearCalls, 1);
    expect(cache.clearLiveImagesCalls, 1);
  });
}

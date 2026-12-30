import 'package:fl_clash/manager/app_manager.dart';
import 'package:fl_clash/plugins/app_icon.dart';
import 'package:fl_clash/views/dashboard/widgets/exit_flag_globe.dart';
import 'package:fl_clash/widgets/icon.dart';
import 'package:flutter/services.dart';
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

class _FakeAppIconSource extends AppIconSource {
  @override
  Future<String?> loadIconFile(String id) async =>
      id.isEmpty ? '/tmp/fallback.png' : '/tmp/$id.png';
}

class _SpyAssetBundle extends CachingAssetBundle {
  int loadCalls = 0;

  @override
  Future<ByteData> load(String key) {
    loadCalls++;
    return Future.error(StateError('unexpected asset load: $key'));
  }

  @override
  Future<String> loadString(String key, {bool cache = true}) {
    loadCalls++;
    return Future.error(StateError('unexpected string load: $key'));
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
    expect(cache.maximumSize, 60);
    expect(cache.maximumSizeBytes, 16 << 20);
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

  test('clearOhosImageCache clears image and icon caches only on OHOS', () async {
    final cache = _SpyImageCache();
    final source = _FakeAppIconSource();
    await source.getPackageIcon('com.example.app');
    await source.getOwnPackageIcon('com.example.app');
    var iconClearCalls = 0;

    clearOhosImageCache(
      isOhos: false,
      imageCache: cache,
      onClearIcons: () => iconClearCalls++,
    );
    expect(cache.clearCalls, 0);
    expect(cache.clearLiveImagesCalls, 0);
    expect(iconClearCalls, 0);
    expect(source.getCachedPackageIcon('com.example.app'), isNotNull);
    expect(source.getCachedOwnPackageIcon('com.example.app'), isNotNull);

    clearOhosImageCache(
      isOhos: true,
      imageCache: cache,
      onClearIcons: () {
        iconClearCalls++;
        clearCachedIcons();
      },
    );
    expect(cache.clearCalls, 1);
    expect(cache.clearLiveImagesCalls, 1);
    expect(iconClearCalls, 1);
    expect(source.getCachedPackageIcon('com.example.app'), isNull);
    expect(source.getCachedOwnPackageIcon('com.example.app'), isNull);
  });

  test('iconCacheLimitBytes tightens only on OHOS', () {
    expect(iconCacheLimitBytes(isOhos: false), 16 << 20);
    expect(iconCacheLimitBytes(isOhos: true), 4 << 20);
    expect(iconCacheLimitBytes(isOhos: true), ohosMaxCachedIconBytes);
  });

  test('FlagGlobe.load skips shader and offscreen texture on OHOS', () async {
    final bundle = _SpyAssetBundle();
    final globe = await FlagGlobe.load(
      bundle: bundle,
      from: 'us',
      to: 'jp',
      pixels: 96,
      isOhos: true,
    );
    expect(globe, isNull);
    expect(bundle.loadCalls, 0);
  });
}

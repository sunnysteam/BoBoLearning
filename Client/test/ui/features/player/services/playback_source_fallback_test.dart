import 'package:bobo_learning/ui/features/player/services/playback_source_fallback.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('边缘地址只能切换到同源回退地址一次', () {
    final primary = Uri.parse('https://edge.example/video.mp4');
    final fallback = Uri.parse('https://app.example/api/video/content');
    final source = PlaybackSourceFallback(primaryUri: primary, fallbackUri: fallback);

    expect(source.activeUri, primary);
    expect(source.canActivateFallback, isTrue);

    expect(source.activateFallback(), isTrue);
    expect(source.activeUri, fallback);
    expect(source.canActivateFallback, isFalse);
    expect(source.activateFallback(), isFalse);
    expect(source.activeUri, fallback);
  });

  test('没有回退地址时始终保留主地址', () {
    final primary = Uri.parse('https://app.example/video.m3u8');
    final source = PlaybackSourceFallback(primaryUri: primary);

    expect(source.canActivateFallback, isFalse);
    expect(source.activateFallback(), isFalse);
    expect(source.activeUri, primary);
  });

  test('存在独立 MP4 地址时允许在 hls.js 不可用后回退，否则拒绝把清单交给原生标签', () {
    final hls = Uri.parse('https://app.example/api/v1/videos/1/hls/v1/index.m3u8');
    final mp4 = Uri.parse('https://app.example/api/v1/videos/1/stream');
    final otherPlaylist = Uri.parse('https://app.example/api/v1/videos/1/fallback.M3U8');

    expect(hasIndependentDirectFallback(mp4, null), isTrue);
    expect(hasIndependentDirectFallback(mp4, hls), isTrue);
    expect(hasIndependentDirectFallback(hls, hls), isFalse);
    expect(hasIndependentDirectFallback(otherPlaylist, hls), isFalse);
  });
}

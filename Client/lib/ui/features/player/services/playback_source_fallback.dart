/// 判断在 Web 端无法加载或不支持 hls.js 时，是否仍存在独立的非 HLS 直链可供回退。
///
/// 正式 HLS 资产的 `streamUrl` 与 `hlsUrl` 可能指向同一 `.m3u8` 清单；此时不能再
/// 把清单地址直接交给不支持原生 HLS 的浏览器 `<video>` 元素。
bool hasIndependentDirectFallback(Uri streamUri, Uri? hlsUri) {
  if (hlsUri == null) {
    return true;
  }
  if (streamUri == hlsUri) {
    return false;
  }
  return !streamUri.path.toLowerCase().endsWith('.m3u8');
}

/// 维护媒体主地址与一次性回退地址，避免网络恢复流程反复切换来源。
class PlaybackSourceFallback {
  PlaybackSourceFallback({required this.primaryUri, this.fallbackUri}) : _activeUri = primaryUri;

  final Uri primaryUri;
  final Uri? fallbackUri;

  Uri _activeUri;
  bool _fallbackAttempted = false;

  Uri get activeUri => _activeUri;

  bool get canActivateFallback => !_fallbackAttempted && fallbackUri != null;

  bool activateFallback() {
    final fallback = fallbackUri;
    if (_fallbackAttempted || fallback == null) {
      return false;
    }
    _fallbackAttempted = true;
    _activeUri = fallback;
    return true;
  }
}

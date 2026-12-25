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

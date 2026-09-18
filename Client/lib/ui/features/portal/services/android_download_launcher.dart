import 'package:bobo_learning/ui/features/portal/services/android_download_launcher_io.dart'
    if (dart.library.js_interop) 'package:bobo_learning/ui/features/portal/services/android_download_launcher_web.dart'
    as platform;

/// 打开同源 Android APK 下载与安装说明页。
void openAndroidDownloadPage() => platform.openPlatformAndroidDownloadPage();

import 'dart:async';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/repositories/app_update_repository_impl.dart';
import 'package:bobo_learning/data/repositories/cloud_media_repository_impl.dart';
import 'package:bobo_learning/data/repositories/video_repository_impl.dart';
import 'package:bobo_learning/data/services/app_update_api_service.dart';
import 'package:bobo_learning/data/services/auth_api_service.dart';
import 'package:bobo_learning/data/services/auth_session_store.dart';
import 'package:bobo_learning/data/services/authenticated_http_client.dart';
import 'package:bobo_learning/data/services/cloud_media_api_service.dart';
import 'package:bobo_learning/data/services/comments_api_service.dart';
import 'package:bobo_learning/data/services/favorites_api_service.dart';
import 'package:bobo_learning/data/services/http_client_factory.dart';
import 'package:bobo_learning/data/services/video_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/auth/view_models/auth_view_model.dart';
import 'package:bobo_learning/ui/features/auth/views/login_page.dart';
import 'package:bobo_learning/ui/features/cloud/view_models/cloud_media_view_model.dart';
import 'package:bobo_learning/ui/features/cloud/views/cloud_media_page.dart';
import 'package:bobo_learning/ui/features/comments/view_models/comments_view_model.dart';
import 'package:bobo_learning/ui/features/comments/widgets/comments_scope.dart';
import 'package:bobo_learning/ui/features/home/view_models/home_view_model.dart';
import 'package:bobo_learning/ui/features/home/views/home_page.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:bobo_learning/ui/features/portal/views/portal_page.dart';
import 'package:bobo_learning/ui/features/profile/view_models/favorites_view_model.dart';
import 'package:bobo_learning/ui/features/profile/views/user_center_page.dart';
import 'package:bobo_learning/ui/features/profile/widgets/favorites_scope.dart';
import 'package:bobo_learning/ui/features/update/services/app_update_platform.dart';
import 'package:bobo_learning/ui/features/update/view_models/app_update_view_model.dart';
import 'package:bobo_learning/ui/features/update/views/app_update_prompt_host.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

/// 菠萝乐园应用根节点，统一管理应用级依赖的生命周期。
class BoBoLearningApp extends StatefulWidget {
  const BoBoLearningApp({
    required this.config,
    this.httpClient,
    this.authSessionStore,
    this.appUpdatePlatform,
    super.key,
  });

  final AppConfig config;
  final http.Client? httpClient;
  final AuthSessionStore? authSessionStore;
  final AppUpdatePlatform? appUpdatePlatform;

  @override
  State<BoBoLearningApp> createState() => _BoBoLearningAppState();
}

class _BoBoLearningAppState extends State<BoBoLearningApp> with WidgetsBindingObserver {
  late final http.Client _httpClient;
  late final AuthenticatedHttpClient _authenticatedHttpClient;
  late final bool _ownsHttpClient;
  late final AuthViewModel _authViewModel;
  late final FavoritesViewModel _favoritesViewModel;
  late final CommentsViewModel _commentsViewModel;
  late final VideoRepositoryImpl _videoRepository;
  late final CloudMediaRepositoryImpl _cloudRepository;
  late final HomeViewModel _homeViewModel;
  late final CloudMediaViewModel _cloudVideoViewModel;
  late final CloudMediaViewModel _cloudAlbumViewModel;
  late final AppUpdateViewModel _appUpdateViewModel;
  final PlaybackControllerFactory _playbackControllerFactory = const VideoPlayerControllerFactory();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  AuthState _lastAuthState = AuthState.initializing;
  int? _lastAuthAccountId;
  String? _lastAccessToken;
  int _authSessionEpoch = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsHttpClient = widget.httpClient == null;
    _httpClient = widget.httpClient ?? createHttpClient();
    _authViewModel = AuthViewModel(
      apiService: AuthApiService(client: _httpClient, apiBaseUri: widget.config.apiBaseUri),
      sessionStore: widget.authSessionStore ?? SharedPreferencesAuthSessionStore(),
    )..addListener(_handleAuthStateChanged);
    _authenticatedHttpClient = AuthenticatedHttpClient(
      inner: _httpClient,
      accessTokenProvider: () => _authViewModel.accessToken,
      onUnauthorized: _authViewModel.handleUnauthorized,
      sessionEpochProvider: () => _authSessionEpoch,
    );
    final VideoApiService apiService = VideoApiService(
      client: _authenticatedHttpClient,
      apiBaseUri: widget.config.apiBaseUri,
    );
    _videoRepository = VideoRepositoryImpl(
      apiService: apiService,
      config: widget.config,
      httpHeadersProvider: () => _authViewModel.authorizationHeaders,
    );
    _homeViewModel = HomeViewModel(repository: _videoRepository);
    _cloudRepository = CloudMediaRepositoryImpl(
      apiService: CloudMediaApiService(
        client: _authenticatedHttpClient,
        apiBaseUri: widget.config.apiBaseUri,
      ),
      config: widget.config,
      httpHeadersProvider: () => _authViewModel.authorizationHeaders,
    );
    _cloudVideoViewModel = CloudMediaViewModel(
      repository: _cloudRepository,
      kind: CloudMediaKind.video,
    );
    _cloudAlbumViewModel = CloudMediaViewModel(
      repository: _cloudRepository,
      kind: CloudMediaKind.photo,
    );
    _favoritesViewModel = FavoritesViewModel(
      api: FavoritesApiService(client: _authenticatedHttpClient, config: widget.config),
    );
    _commentsViewModel = CommentsViewModel(
      api: CommentsApiService(client: _authenticatedHttpClient, config: widget.config),
    );
    _appUpdateViewModel = AppUpdateViewModel(
      repository: AppUpdateRepositoryImpl(
        apiService: AppUpdateApiService(client: _httpClient, apiBaseUri: widget.config.apiBaseUri),
        config: widget.config,
      ),
      platform: widget.appUpdatePlatform ?? const MethodChannelAppUpdatePlatform(),
    );
    _appUpdateViewModel.start();
    unawaited(_authViewModel.initialize());
  }

  void _handleAuthStateChanged() {
    final next = _authViewModel.state;
    final accountId = _authViewModel.user?.id;
    final accessToken = _authViewModel.accessToken;
    if (accountId != _lastAuthAccountId ||
        accessToken != _lastAccessToken ||
        (_lastAuthState == AuthState.signedIn && next != AuthState.signedIn)) {
      _authSessionEpoch += 1;
      _lastAuthAccountId = accountId;
      _lastAccessToken = accessToken;
    }
    _favoritesViewModel.setAccount(accountId);
    _commentsViewModel.setAccount(accountId);
    _homeViewModel.setAccount(accountId);
    _cloudVideoViewModel.setAccount(accountId);
    _cloudAlbumViewModel.setAccount(accountId);
    if (_lastAuthState == AuthState.signedIn && next == AuthState.signedOut) {
      _navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
    _lastAuthState = next;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _appUpdateViewModel.onAppResumed();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authViewModel
      ..removeListener(_handleAuthStateChanged)
      ..dispose();
    _appUpdateViewModel.dispose();
    _favoritesViewModel.dispose();
    _commentsViewModel.dispose();
    _cloudVideoViewModel.dispose();
    _cloudAlbumViewModel.dispose();
    _homeViewModel.dispose();
    _authenticatedHttpClient.close();
    if (_ownsHttpClient) {
      _httpClient.close();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FavoritesScope(
      viewModel: _favoritesViewModel,
      videoRepository: _videoRepository,
      cloudRepository: _cloudRepository,
      playbackFactory: _playbackControllerFactory,
      headersProvider: () => _authViewModel.authorizationHeaders,
      child: CommentsScope(
        viewModel: _commentsViewModel,
        child: MaterialApp(
          navigatorKey: _navigatorKey,
          debugShowCheckedModeBanner: false,
          title: '菠萝乐园',
          theme: AppTheme.light,
          builder: (context, child) => GlassAccessibilityScope(
            // 高对比模式不改变产品指定的玻璃材质；reduceMotion 留空，
            // 继续从 MediaQuery 继承系统的“移除动画”设置。
            reduceTransparency: false,
            child: child!,
          ),
          home: ListenableBuilder(
            listenable: _authViewModel,
            builder: (context, _) => switch (_authViewModel.state) {
              AuthState.initializing => const AuthLoadingPage(),
              AuthState.signedOut => LoginPage(viewModel: _authViewModel),
              AuthState.signedIn => AppUpdatePromptHost(
                viewModel: _appUpdateViewModel,
                child: PortalPage(
                  userCenterPageBuilder: (_) => UserCenterPage(
                    viewModel: _authViewModel,
                    appUpdateViewModel: _appUpdateViewModel,
                  ),
                  earlyLearningPageBuilder: (_) => HomePage(
                    showBackButton: true,
                    playbackControllerFactory: _playbackControllerFactory,
                    viewModel: _homeViewModel,
                  ),
                  videoPageBuilder: (_) => CloudVideoPage(
                    viewModel: _cloudVideoViewModel,
                    playbackControllerFactory: _playbackControllerFactory,
                  ),
                  albumPageBuilder: (_) => CloudAlbumPage(viewModel: _cloudAlbumViewModel),
                ),
              ),
            },
          ),
        ),
      ),
    );
  }
}

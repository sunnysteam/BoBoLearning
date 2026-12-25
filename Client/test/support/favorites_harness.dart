import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/favorites_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:bobo_learning/domain/repositories/video_repository.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:bobo_learning/ui/features/profile/view_models/favorites_view_model.dart';
import 'package:bobo_learning/ui/features/profile/widgets/favorites_scope.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class FavoritesHarness {
  final records = <Map<String, dynamic>>[];
  final writes = <Map<String, dynamic>>[];
  bool failRead = false;
  bool failWrite = false;
  Completer<http.Response>? readGate;
  Completer<http.Response>? writeGate;
  final repository = FavoriteTestRepository();
  final playback = FavoriteTestPlaybackFactory();
  late final api = FavoritesApiService(
    config: AppConfig(apiBaseUri: Uri.parse('https://service.test/api/v1/')),
    client: MockClient((request) async {
      if (request.method == 'GET') {
        if (readGate != null) return readGate!.future;
        return failRead
            ? reply({
                'error': {'message': '读取失败，请重试'},
              }, 503)
            : reply({'items': records});
      }
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      writes.add(body);
      if (writeGate != null) return writeGate!.future;
      if (failWrite) {
        return reply({
          'error': {'message': '保存失败，请重试'},
        }, 503);
      }
      records.removeWhere(
        (entry) =>
            entry['category'] == body['category'] &&
            entry['source'] == body['source'] &&
            entry['mediaId'] == body['mediaId'],
      );
      if (body['isFavorite'] == true) {
        records.add(
          record(body['category'] as String, body['source'] as String, body['mediaId'] as String),
        );
      }
      return reply({'isFavorite': body['isFavorite']});
    }),
  );
  late final model = FavoritesViewModel(api: api)..setAccount(1);
  Widget wrap(Widget child) => FavoritesScope(
    viewModel: model,
    videoRepository: repository,
    cloudRepository: repository,
    playbackFactory: playback,
    headersProvider: () => {},
    child: MaterialApp(theme: AppTheme.light, home: child),
  );
  static Map<String, dynamic> record(String category, String source, String id) => {
    'category': category,
    'source': source,
    'mediaId': id,
    'title': '收藏-$id',
    'createdAt': 100,
    'coverUrl': null,
    'available': true,
  };
  static http.Response reply(Object json, [int status = 200]) => http.Response(
    jsonEncode(json),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

class FavoriteTestRepository implements VideoRepository, CloudMediaRepository {
  bool missing = false;
  int fetches = 0;
  Completer<List<CloudMediaItem>>? cloudMediaGate;
  List<CloudMediaItem>? customCloudItems;
  @override
  Future<List<VideoItem>> fetchVideos() async {
    fetches++;
    return missing ? [] : [video('1'), video('2')];
  }

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async {
    fetches++;
    if (cloudMediaGate != null) return cloudMediaGate!.future;
    if (customCloudItems != null) return customCloudItems!;
    return missing ? [] : [media('1', kind), media('2', kind)];
  }

  static VideoItem video(String id) => VideoItem(
    id: id,
    title: '视频$id',
    coverUri: Uri.parse('https://service.test/$id.png'),
    streamUri: Uri.parse('https://service.test/$id.mp4'),
  );
  static CloudMediaItem media(String id, CloudMediaKind kind, {int commentCount = 0}) =>
      CloudMediaItem(
        id: id,
        source: 'quark',
        fileName: '媒体$id',
        kind: kind,
        sizeBytes: 100,
        modifiedAt: 0,
        commentCount: commentCount,
        thumbnailUri: Uri.parse('https://service.test/$id.png'),
        contentUri: Uri.parse('https://service.test/$id'),
        directContentUri: Uri.parse('https://service.test/$id'),
      );
}

class FavoriteTestPlaybackFactory implements PlaybackControllerFactory {
  final controllers = <FavoriteTestPlayback>[];
  @override
  PlaybackController create(Uri streamUri, {Uri? hlsUri}) {
    final controller = FavoriteTestPlayback();
    controllers.add(controller);
    return controller;
  }
}

class FavoriteTestPlayback extends PlaybackController {
  bool playing = false;
  @override
  PlaybackSnapshot get snapshot => PlaybackSnapshot(
    isInitialized: true,
    isPlaying: playing,
    isBuffering: false,
    isCompleted: false,
    position: Duration.zero,
    duration: const Duration(minutes: 1),
    size: const Size(400, 600),
  );
  @override
  Widget buildVideo() => const ColoredBox(color: Color(0xff334455));
  @override
  Future<void> initialize() async {}
  @override
  Future<void> play() async {
    playing = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    playing = false;
    notifyListeners();
  }

  @override
  Future<void> seekTo(Duration position) async {}
}

import 'package:bobo_learning/data/models/video_api_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('VideoApiModel', () {
    test('可以解析完整的视频条目', () {
      final model = VideoApiModel.fromJson(const {
        'id': 'video-1',
        'source': 'quark',
        'title': '认识小动物',
        'folderPath': '动物世界/幼儿班',
        'coverUrl': '/api/v1/cloud/media/video-1/thumbnail',
        'streamUrl': '/api/v1/cloud/media/video-1/content',
        'edgeStreamUrl': '/api/v1/cloud/media/video-1/direct',
        'androidDirectLeaseUrl': '/api/v1/cloud/media/video-1/android-direct-lease',
        'favoriteCount': 4,
        'commentCount': 2,
      });

      expect(model.id, 'video-1');
      expect(model.source, 'quark');
      expect(model.title, '认识小动物');
      expect(model.folderPath, '动物世界/幼儿班');
      expect(model.coverUrl, '/api/v1/cloud/media/video-1/thumbnail');
      expect(model.streamUrl, '/api/v1/cloud/media/video-1/content');
      expect(model.edgeStreamUrl, '/api/v1/cloud/media/video-1/direct');
      expect(model.androidDirectLeaseUrl, '/api/v1/cloud/media/video-1/android-direct-lease');
      expect(model.favoriteCount, 4);
      expect(model.commentCount, 2);
    });

    test('兼容旧服务缺少可选字段', () {
      final model = VideoApiModel.fromJson(const {
        'id': 'video-1',
        'title': '认识小动物',
        'coverUrl': '/cover',
        'streamUrl': '/stream',
      });

      expect(model.source, 'quark');
      expect(model.folderPath, isEmpty);
      expect(model.edgeStreamUrl, isNull);
      expect(model.androidDirectLeaseUrl, isNull);
      expect(model.favoriteCount, 0);
      expect(model.commentCount, 0);
    });

    test('字段缺失时给出明确错误', () {
      expect(
        () => VideoApiModel.fromJson(const {
          'id': 'video-1',
          'title': '',
          'coverUrl': '/cover',
          'streamUrl': '/stream',
        }),
        throwsA(isA<FormatException>().having((error) => error.message, '错误信息', contains('title'))),
      );
    });
  });
}

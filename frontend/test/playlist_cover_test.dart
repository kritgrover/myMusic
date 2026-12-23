import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music_downloader/models/playlist.dart';
import 'package:music_downloader/services/auth_http_client.dart';
import 'package:music_downloader/services/playlist_service.dart';

void main() {
  const origin = 'http://localhost:8000';
  final requests = <http.Request>[];
  final service = PlaylistService(
    baseUrl: origin,
    client: AuthHttpClient(
      baseUrl: origin,
      client: MockClient((request) async {
        requests.add(request);
        return http.Response('{}', 200);
      }),
    ),
  );
  setUp(requests.clear);

  test('cover upload matches MIME type and suffix to picked image bytes',
      () async {
    final samples = {
      'jpeg': [0xff, 0xd8, 0xff, 0xe0],
      'png': [0x89, ...ascii.encode('PNG\r\n'), 0x1a, 0x0a],
      'gif': ascii.encode('GIF89a'),
      'webp': ascii.encode('RIFF1234WEBP'),
    };
    for (final entry in samples.entries) {
      final type = entry.key;
      final extension = type == 'jpeg' ? 'jpg' : type;
      await service.uploadPlaylistCover(
          'mix', entry.value, type == 'jpeg' ? 'camera' : 'old.jpg');
      final request = requests.last;
      expect(request.method, 'POST');
      expect(request.url.path, '/playlists/mix/cover/upload');
      final multipart = latin1.decode(request.bodyBytes);
      expect(multipart, contains('name="file"; filename="cover.$extension"'));
      expect(multipart, contains('content-type: image/$type'));
      expect(multipart, contains(latin1.decode(entry.value)));
    }
  });

  test('non-image file with a photo suffix is rejected before upload',
      () async {
    await expectLater(
      service.uploadPlaylistCover('mix', [0, 1, 2], 'cover.png'),
      throwsFormatException,
    );
    expect(requests, isEmpty);
  });

  test('refreshes uploaded cover on edit without rewriting third-party URLs',
      () {
    final playlist = Playlist(
      id: 'mix',
      name: 'Mix',
      tracks: const [],
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      coverImage: '/playlists/mix/cover',
    );
    final original = service.coverImageUrl(playlist);
    final edited = service
        .coverImageUrl(playlist.copyWith(updatedAt: DateTime(2026, 1, 2)));
    expect(original, startsWith('$origin/playlists/mix/cover?'));
    expect(edited, isNot(original));
    const external = 'https://example.org/cover.png?v=1';
    expect(service.coverImageUrl(playlist.copyWith(coverImage: external)),
        external);
  });
}

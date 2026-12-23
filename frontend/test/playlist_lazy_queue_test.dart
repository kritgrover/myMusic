import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music_downloader/models/playlist.dart';
import 'package:music_downloader/models/queue_item.dart';
import 'package:music_downloader/screens/playlist_detail_screen.dart';
import 'package:music_downloader/services/api_service.dart';
import 'package:music_downloader/services/offline_download_service.dart';
import 'package:music_downloader/services/player_state_service.dart';
import 'package:music_downloader/services/playlist_service.dart';
import 'package:music_downloader/services/queue_service.dart';
import 'package:music_downloader/services/recently_played_service.dart';

class _Library extends PlaylistService {
  @override
  Future<Playlist?> getPlaylist(String id) async => null;
}

class _Api extends ApiService {
  final resolved = <String>[];
  Completer<String?>? first;
  static const source = 'https://www.youtube.com/watch?v=abcdefghijk';

  @override
  Future<String?> resolveToYouTubeUrl(String? url, String title, String? artist,
      {String? album, double? duration, String? spotifyId}) async {
    resolved.add(title);
    if (resolved.length == 1 && first != null) return first!.future;
    return source;
  }
}

class _History implements RecentlyPlayedService {
  final playlists = <String>[];

  @override
  Future<void> addPlaylist(
      {required String playlistId,
      required String title,
      String? thumbnail}) async {
    playlists.add(playlistId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Player implements PlayerStateService {
  final streams = <String>[];
  final files = <String>[];

  @override
  String? get currentTrackUrl => null;

  @override
  Future<void> streamTrack(String streamingUrl,
      {String? trackName,
      String? trackArtist,
      String? url,
      String? album,
      double? duration,
      String? spotifyId,
      bool skipRecentlyPlayed = false}) async {
    streams.add(trackName!);
  }

  @override
  Future<void> playTrack(String filename,
      {String? trackName,
      String? trackArtist,
      String? url,
      String? album,
      double? duration,
      String? spotifyId,
      bool skipRecentlyPlayed = false}) async {
    files.add(filename);
  }

  @override
  Future<void> preloadTrack(String filename) async {}

  @override
  Future<void> preloadTrackUrl(String url) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late QueueService queue;
  late _Api api;
  late _Player player;
  late _History history;
  late OfflineDownloadService offline;

  setUp(() {
    queue = QueueService();
    api = _Api();
    player = _Player();
    history = _History();
    offline = OfflineDownloadService(supported: false);
  });
  tearDown(() {
    queue.dispose();
    offline.dispose();
  });

  Future<void> show(WidgetTester tester) async {
    final playlist = Playlist(
      id: 'mix',
      name: 'My mix',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      tracks: List.generate(
          320,
          (index) => PlaylistTrack(
                id: '$index',
                title: 'Song $index',
                artist: 'An artist',
                duration: 180,
                spotifyId: '1234567890123456789012',
                filename: index == 1 ? 'saved.mp3' : '',
                url: index == 319 ? null : 'https://example.org/track/$index',
              )),
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PlaylistDetailScreen(
          playlist: playlist,
          playlistService: _Library(),
          playerStateService: player,
          queueService: queue,
          apiService: api,
          offlineService: offline,
          recentlyPlayedService: history,
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('play queues all metadata and only waits for the first recording',
      (tester) async {
    await show(tester);
    api.first = Completer();
    await tester.tap(find.text('Play'));
    await tester.pumpAndSettle();
    expect(queue.queueLength, 320);
    expect(queue.currentIndex, 0);
    expect(api.resolved, ['Song 0']);
    expect(player.streams, isEmpty);
    expect(queue.queue.last.url, isNull);
    expect(queue.queue[2].originalUrl, 'https://example.org/track/2');
    expect(queue.queue[2].spotifyId, '1234567890123456789012');
    expect(queue.queue[2].duration, 180);

    api.first!.complete(_Api.source);
    await tester.pumpAndSettle();
    expect(player.streams, ['Song 0']);
    expect(history.playlists, ['mix']);
    expect(api.resolved, ['Song 0']); // The next song is already downloaded.

    await tester.pumpWidget(const SizedBox.shrink());
    await queue.playNext(player);
    await tester.pump();
    expect(player.files, ['saved.mp3']);
    expect(api.resolved, ['Song 0', 'Song 2']); // Preload one song ahead.
    await queue.playItem(319, player);
    expect(player.streams, ['Song 0', 'Song 319']);
    expect(api.resolved, ['Song 0', 'Song 2', 'Song 319']);
  });

  testWidgets('appending a mix leaves playback alone and resolves no songs',
      (tester) async {
    queue.addToQueue(QueueItem(id: 'earlier', filename: 'existing.mp3'));
    await show(tester);
    await tester.tap(find.byTooltip('Add playlist to queue'));
    await tester.pumpAndSettle();
    expect(queue.queueLength, 321);
    expect(queue.queue.first.id, 'earlier');
    expect(queue.queue[2].filename, 'saved.mp3');
    expect(queue.queue[2].originalUrl, 'https://example.org/track/1');
    expect(api.resolved, isEmpty);
    expect(player.streams, isEmpty);
    expect(player.files, isEmpty);
    await queue.playItem(1, player);
    expect(player.streams, ['Song 0']);
  });

  testWidgets('shuffle starts one song and only preloads the next',
      (tester) async {
    queue.addToQueue(QueueItem(id: 'earlier', filename: 'existing.mp3'));
    await show(tester);
    await tester.tap(find.text('Shuffle'));
    await tester.pumpAndSettle();
    expect(queue.queueLength, 320);
    expect(queue.currentIndex, 0);
    expect(queue.queue.map((item) => item.id), isNot(contains('earlier')));
    expect(api.resolved.length, lessThanOrEqualTo(2));
    expect(player.streams.length + player.files.length, 1);
    expect(history.playlists, ['mix']);
  });
}

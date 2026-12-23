import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music_downloader/models/playlist.dart';
import 'package:music_downloader/screens/playlist_detail_screen.dart';
import 'package:music_downloader/screens/playlists_screen.dart';
import 'package:music_downloader/services/offline_download_service.dart';
import 'package:music_downloader/services/player_state_service.dart';
import 'package:music_downloader/services/playlist_service.dart';
import 'package:music_downloader/services/queue_service.dart';

class _Library extends PlaylistService {
  final List<Playlist> playlists;

  _Library(this.playlists);

  @override
  Future<List<Playlist>> getAllPlaylists() async => playlists;

  @override
  Future<Playlist?> getPlaylist(String id) async => null;
}

class _Player implements PlayerStateService {
  @override
  String? get currentTrackUrl => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Browser extends ChangeNotifier implements OfflineDownloadService {
  @override
  bool get isSupported => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Playlist _mix(int count) => Playlist(
      id: 'mix',
      name: 'A long playlist name that must fit on a phone',
      tracks: List.generate(
          count,
          (index) => PlaylistTrack(
              id: '$index', title: 'Song ${count - index}', filename: '')),
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

Future<void> _show(WidgetTester tester, Widget child,
    {double height = 204}) async {
  tester.view.physicalSize = const Size(320, 568);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      // Leave room for the app bar, Library tabs, player and navigation.
      body: SizedBox(height: height, child: child),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('search route gets a Back button without an inline callback',
      (tester) async {
    final playlist = _mix(0);
    await _show(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: PlaylistDetailScreen(
                playlist: playlist,
                playlistService: _Library([playlist]),
              ),
            ),
          )),
          child: const Text('Search result'),
        ),
      ),
    );
    await tester.tap(find.text('Search result'));
    await tester.pumpAndSettle();
    expect(find.byType(BackButton), findsOneWidget);
    expect(find.byTooltip('Back to playlists'), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('Search result'), findsOneWidget);
  });

  testWidgets('short library can scroll to an empty playlist and back',
      (tester) async {
    final playlist = _mix(0);
    await _show(tester, PlaylistsScreen(playlistService: _Library([playlist])));
    expect(find.byTooltip('New Playlist'), findsOneWidget);
    expect(find.byTooltip('Sort playlists'), findsOneWidget);
    await tester.ensureVisible(find.text(playlist.name));
    await tester.pumpAndSettle();
    await tester.tap(find.text(playlist.name));
    await tester.pumpAndSettle();
    expect(find.byType(PlaylistDetailScreen), findsOneWidget);
    expect(find.byType(BackButton), findsNothing);
    await tester.ensureVisible(find.text('Add Songs'));
    await tester.pumpAndSettle();
    expect(find.text('Add Songs').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('Back to playlists'));
    await tester.pumpAndSettle();
    expect(find.byType(PlaylistDetailScreen), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty library can scroll to the creation button with keyboard',
      (tester) async {
    await _show(tester, PlaylistsScreen(playlistService: _Library([])),
        height: 100);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(
        find.text('Create Your First Playlist').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact playlist keeps editing, sorting and track menus usable',
      (tester) async {
    final playlist = _mix(300);
    final queue = QueueService();
    final browser = _Browser();
    addTearDown(queue.dispose);
    addTearDown(browser.dispose);
    await _show(
        tester,
        PlaylistDetailScreen(
          playlist: playlist,
          playlistService: _Library([playlist]),
          playerStateService: _Player(),
          queueService: queue,
          offlineService: browser,
          onBack: () {},
        ));
    expect(find.text('Play').hitTestable(), findsOneWidget);
    expect(find.byTooltip('Shuffle'), findsOneWidget);
    expect(find.byTooltip('Add songs'), findsOneWidget);
    expect(find.text('Song 300').hitTestable(), findsOneWidget);
    expect(find.text('Song 1'), findsNothing);
    await tester.tap(find.byTooltip('Sort tracks'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Song'));
    await tester.pumpAndSettle();
    expect(find.text('Song 1').hitTestable(), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -350));
    await tester.pumpAndSettle();
    expect(find.byTooltip('More song actions').hitTestable(), findsWidgets);
    expect(find.byTooltip('Back to playlists').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('More playlist actions'));
    await tester.pumpAndSettle();
    expect(find.text('Prepare missing tracks on server'), findsOneWidget);
    expect(find.text('Make public'), findsOneWidget);
    expect(find.text('Add playlist to queue'), findsOneWidget);
    expect(find.text('Rename playlist'), findsOneWidget);
    await tester.tap(find.text('Edit playlist cover'));
    await tester.pumpAndSettle();
    expect(find.text('Choose from Gallery'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

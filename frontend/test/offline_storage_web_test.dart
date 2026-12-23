@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:music_downloader/models/queue_item.dart';
import 'package:music_downloader/services/offline_download_service.dart';
import 'package:music_downloader/services/offline_storage.dart';

void main() {
  test('browser library persists across logins but blob URLs never do',
      () async {
    const backend = 'http://192.168.1.20:8000';
    const media = '$backend/downloads/recording.m4a';
    final user = DateTime.now().millisecondsSinceEpoch;
    final audio = List<int>.generate(300000, (i) => i % 256);
    const artwork = [0xff, 0xd8, 0xff, 0xd9];
    var requests = 0;
    final offline = OfflineDownloadService(
      authHeaders: (_) => {'Authorization': 'Bearer fixture'},
      clientFactory: () => MockClient((request) async {
        requests++;
        expect(request.headers['Authorization'], 'Bearer fixture');
        if (request.url.path.endsWith('/artwork')) {
          return http.Response.bytes(artwork, 200,
              headers: {'content-type': 'image/jpeg'});
        }
        return http.Response.bytes(audio, 200,
            headers: {'content-type': 'audio/mp4'});
      }),
    );
    addTearDown(offline.dispose);
    expect(offline.isSupported, isTrue);
    await offline.initialize(userId: user, baseUrl: backend);
    expect(offline.isInitialized, isTrue, reason: offline.lastError);
    await offline
        .downloadTrack(QueueItem(id: 'song', filename: 'recording.m4a'));
    expect(offline.jobs.single.status, OfflineDownloadStatus.complete,
        reason: offline.lastError);
    final url = (await offline.localUrlFor('$media?media_token=expired'))!;
    final image = offline.tracks.single.localArtworkUrl!;
    expect(url, startsWith('blob:'));
    expect(offline.tracks.single.toJson().toString(), isNot(contains('blob:')));
    expect(await http.readBytes(Uri.parse(image)), artwork);
    final response = await http.get(Uri.parse(url));
    expect(response.headers['content-type'], 'audio/mp4');
    expect(response.bodyBytes, audio);

    offline.reset();
    await offline.initialize(userId: user + 1, baseUrl: backend);
    expect(offline.tracks, isEmpty);
    expect(await offline.localUrlFor(media), isNull);
    await expectLater(
        http.get(Uri.parse(url)), throwsA(isA<http.ClientException>()));
    await expectLater(
        http.get(Uri.parse(image)), throwsA(isA<http.ClientException>()));
    await offline.initialize(userId: user, baseUrl: 'http://192.168.1.21:8000');
    expect(offline.tracks, isEmpty);

    await offline.initialize(userId: user, baseUrl: backend);
    expect(offline.isInitialized, isTrue, reason: offline.lastError);
    final restored = (await offline.localUrlFor(media))!;
    expect(restored, isNot(url));
    expect(await http.readBytes(Uri.parse(restored)), audio);
    expect(
        await http.readBytes(Uri.parse(offline.tracks.single.localArtworkUrl!)),
        artwork);
    await offline.backgroundVerification;
    expect(requests, 2);
    await offline.remove(offline.tracks.single.id);
    await expectLater(
        http.get(Uri.parse(restored)), throwsA(isA<http.ClientException>()));
    offline.reset();
    await offline.initialize(userId: user, baseUrl: backend);
    expect(offline.tracks, isEmpty);
  });

  test('cancelled, truncated and oversized downloads leave no files', () async {
    final storage = await createOfflineStorage(
            'limits-${DateTime.now().millisecondsSinceEpoch}')
        as OfflineStorageSession;
    addTearDown(storage.close);
    Future<OfflineStoredFile> write(int bytes, {bool cancel = false}) =>
        storage.writeStream('download.part', Stream.value([1, 2]),
            expectedBytes: bytes, isCancelled: () => cancel);
    await expectLater(write(3), throwsFormatException);
    await expectLater(write(2, cancel: true), throwsA(isA<OfflineCancelled>()));
    await expectLater(write(64 * 1024 * 1024 + 1), throwsStateError);
    expect(await storage.exists('download.part'), isFalse);
  });

  test('only completed files persist and stale tabs cannot erase them',
      () async {
    final scope = 'tabs-${DateTime.now().millisecondsSinceEpoch}';
    Future<OfflineStorageSession> open() async {
      final storage =
          await createOfflineStorage(scope) as OfflineStorageSession;
      addTearDown(storage.close);
      return storage;
    }

    final first = await open();
    expect(await first.readIndex(), isEmpty);
    final saved = await first.writeStream('audio.part', Stream.value([1, 2, 3]),
        isCancelled: () => false);
    await first.rename('audio.part', 'audio.mp3');
    final stale = await open();
    expect(await stale.readIndex(), isEmpty);
    expect(await stale.exists('audio.mp3'), isFalse);
    await first.writeIndex([
      {'relativePath': 'audio.mp3'}
    ]);
    await expectLater(stale.writeIndex([]), throwsStateError);
    final latest = await open();
    expect((await latest.readIndex()).single['relativePath'], 'audio.mp3');
    expect(await latest.validate('audio.mp3', 3, 'wrong'), isFalse);
    expect(await latest.validate('audio.mp3', 3, saved.checksum), isTrue);
    expect(
        (await http.get(Uri.parse(latest.fileUrl('audio.mp3'))))
            .headers['content-type'],
        'audio/mpeg');
    await latest.writeIndex([]);
  });
}

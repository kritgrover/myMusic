import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:web/web.dart' as web;

import 'offline_storage.dart';

const bool offlineStorageSupported = true;

Future<OfflineStorage> createOfflineStorage(String scope) =>
    BrowserOfflineStorage.open(scope);

/// One IndexedDB database per server and account. Blob handles are cheap to
/// restore; audio bytes are read in slices only when checking their integrity.
class BrowserOfflineStorage implements OfflineStorageSession {
  static const _store = 'downloads';
  static const _catalog = 'catalog';
  static const _fileLimit = 64 * 1024 * 1024;
  static const _libraryLimit = 512 * 1024 * 1024;

  final web.IDBDatabase _database;
  final _files = <String, web.Blob>{};
  final _digests = <String, Future<String>>{};
  final _urls = <String, String>{};
  Set<String> _saved = {};
  String? _index;
  bool _closed = false;

  BrowserOfflineStorage._(this._database);

  static Future<BrowserOfflineStorage> open(String scope) async {
    final request = web.window.indexedDB.open('myMusic-offline-$scope', 1);
    request.onupgradeneeded = ((web.Event _) {
      (request.result as web.IDBDatabase).createObjectStore(_store);
    }).toJS;
    final database = await _result(request) as web.IDBDatabase;
    database.onversionchange = ((web.Event _) => database.close()).toJS;
    return BrowserOfflineStorage._(database);
  }

  static Future<JSAny?> _result(web.IDBRequest request) {
    final done = Completer<JSAny?>();
    request.onsuccess = ((web.Event _) => done.complete(request.result)).toJS;
    request.onerror = ((web.Event _) {
      done.completeError(StateError('Browser storage: ${request.error?.name}'));
    }).toJS;
    return done.future;
  }

  @override
  Future<List<Map<String, dynamic>>> readIndex() async {
    final store = _database.transaction(_store.toJS).objectStore(_store);
    final records = await _result(store.getAll()) as JSArray<JSAny>;
    for (final record in records.toDart) {
      if (record.typeofEquals('string')) {
        _index = (record as JSString).toDart;
      } else {
        final pair = (record as JSArray<JSAny>).toDart;
        _files[(pair[0] as JSString).toDart] = pair[1] as web.Blob;
      }
    }
    _saved = _files.keys.toSet();
    if (_index == null) return [];
    return (jsonDecode(_index!) as List).cast<Map<String, dynamic>>();
  }

  @override
  Future<void> writeIndex(List<Map<String, dynamic>> entries) async {
    final names = <String>{
      for (final track in entries) ...[
        track['relativePath'] as String,
        if (track['artworkPath'] != null &&
            _files.containsKey(track['artworkPath']))
          track['artworkPath'] as String,
      ],
    };
    final bytes =
        names.fold<int>(0, (total, name) => total + _files[name]!.size);
    if (bytes > _libraryLimit) {
      throw StateError('Not enough space in the 512 MiB browser library.');
    }
    final encoded = jsonEncode(entries);
    final transaction = _database.transaction(_store.toJS, 'readwrite');
    final store = transaction.objectStore(_store);
    final done = Completer<void>();
    transaction.oncomplete = ((web.Event _) => done.complete()).toJS;
    transaction.onabort = ((web.Event _) {
      final error = transaction.error?.name;
      done.completeError(StateError(error == 'QuotaExceededError'
          ? 'Not enough space in browser storage.'
          : 'Browser storage changed or is unavailable. Reload and retry.'));
    }).toJS;
    // Keep files and metadata in a single atomic update. Check the snapshot
    // inside that transaction so a stale tab cannot overwrite another tab.
    final current = store.get(_catalog.toJS);
    current.onsuccess = ((web.Event _) {
      if ((current.result as JSString?)?.toDart != _index) {
        transaction.abort();
        return;
      }
      for (final name in names.difference(_saved)) {
        store.put(<JSAny>[name.toJS, _files[name]!].toJS, name.toJS);
      }
      for (final name in _saved.difference(names)) {
        store.delete(name.toJS);
      }
      store.put(encoded.toJS, _catalog.toJS);
    }).toJS;
    await done.future;
    _saved = names;
    _index = encoded;
  }

  // Temporary files never enter IndexedDB. A tab closed before writeIndex()
  // leaves the last complete catalog in place.
  @override
  Future<void> cleanTemporaryFiles() async {}

  @override
  Future<OfflineStoredFile> writeStream(
    String name,
    Stream<List<int>> stream, {
    int? expectedBytes,
    required bool Function() isCancelled,
    void Function(int bytes)? onProgress,
  }) async {
    void check(int size) {
      if (_closed || isCancelled()) throw const OfflineCancelled();
      if (size > _fileLimit) {
        throw StateError('Browser downloads are limited to 64 MiB per file.');
      }
    }

    check(expectedBytes ?? 0);
    final parts = <web.BlobPart>[];
    var size = 0;
    final digest = await sha256.bind(stream.map((chunk) {
      size += chunk.length;
      check(size);
      final data = Uint8List.fromList(chunk);
      parts.add(data.toJS);
      onProgress?.call(size);
      return data;
    })).first;
    check(size);
    if (size == 0 || (expectedBytes != null && size != expectedBytes)) {
      throw const FormatException('Incomplete download. Please retry.');
    }
    _files[name] = web.Blob(parts.toJS);
    _digests[name] = Future.value(digest.toString());
    return OfflineStoredFile(size, digest.toString());
  }

  @override
  Future<void> rename(String from, String to) async {
    final blob = _files.remove(from)!;
    final type = to.endsWith('.m4a')
        ? 'audio/mp4'
        : to.endsWith('.mp3')
            ? 'audio/mpeg'
            : '';
    _files[to] = blob.slice(0, blob.size, type);
    _digests[to] = _digests.remove(from)!;
  }

  @override
  Future<bool> exists(String name) async => _files.containsKey(name);

  @override
  Future<bool> quickValidate(String name, int bytes) async =>
      bytes > 0 && _files[name]?.size == bytes;

  Stream<List<int>> _chunks(web.Blob blob) async* {
    const step = 256 * 1024;
    for (var start = 0; start < blob.size; start += step) {
      if (_closed) throw const OfflineCancelled();
      final buffer = await blob.slice(start, start + step).arrayBuffer().toDart;
      yield buffer.toDart.asUint8List();
    }
  }

  @override
  Future<bool> validate(String name, int bytes, String checksum) async {
    final blob = _files[name];
    if (blob == null || bytes <= 0 || blob.size != bytes) return false;
    // Immutable blobs cannot be modified while being played. Share a single
    // checksum pass between startup validation and an immediate play request.
    final digest = _digests[name] ??=
        sha256.bind(_chunks(blob)).first.then((value) => value.toString());
    try {
      return await digest == checksum;
    } catch (_) {
      _digests.remove(name);
      rethrow;
    }
  }

  @override
  String fileUrl(String name) =>
      _urls[name] ??= web.URL.createObjectURL(_files[name]!);

  @override
  Future<void> delete(String name) async {
    // The persistent deletion was part of the preceding writeIndex.
    _files.remove(name);
    _digests.remove(name);
    final url = _urls.remove(name);
    if (url != null) web.URL.revokeObjectURL(url);
  }

  @override
  void close() {
    _closed = true;
    _database.close();
    for (final url in _urls.values) {
      web.URL.revokeObjectURL(url);
    }
    _urls.clear();
    _digests.clear();
    _files.clear();
  }
}

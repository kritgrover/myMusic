import '../models/playlist.dart';
import '../services/api_service.dart';

/// Associates available files without mutating persisted playlist entries.
/// Metadata matches must be exact, include an artist, and be unambiguous.
List<PlaylistTrack> matchPlaylistDownloads(
  List<PlaylistTrack> tracks,
  List<DownloadedFile> files, {
  Map<String, String> confirmedDownloads = const {},
}) {
  final byName = {for (final file in files) file.filename: file};
  String normalized(String? value) => value?.trim().toLowerCase() ?? '';
  bool conflicts(String? a, String? b) =>
      normalized(a).isNotEmpty &&
      normalized(b).isNotEmpty &&
      normalized(a) != normalized(b);
  return tracks.map((track) {
    final confirmed = confirmedDownloads[track.id];
    final verified = confirmed != null && byName.containsKey(confirmed);
    var filename = verified ? confirmed : track.filename;
    final existing = byName[filename];
    // Imported lists can point to an unrelated file. Prefer the saved video
    // when both artist and title contradict the tags and no job confirmed it.
    if (existing == null ||
        (!verified &&
            ApiService.canonicalYouTubeSource(track.url) != null &&
            conflicts(track.title, existing.title) &&
            conflicts(track.artist, existing.artist))) {
      filename = '';
      final title = track.title.trim().toLowerCase();
      final artist = (track.artist ?? '').trim().toLowerCase();
      if (title.isNotEmpty && artist.isNotEmpty) {
        final matches = files
            .where((file) =>
                (file.title ?? '').trim().toLowerCase() == title &&
                (file.artist ?? '').trim().toLowerCase() == artist)
            .toList();
        if (matches.length == 1) filename = matches.single.filename;
      }
    }
    if (filename == track.filename) return track;
    return PlaylistTrack(
      id: track.id,
      title: track.title,
      artist: track.artist,
      album: track.album,
      filename: filename,
      url: track.url,
      thumbnail: track.thumbnail,
      duration: track.duration,
      spotifyId: track.spotifyId,
    );
  }).toList();
}

import 'dart:convert';
import 'package:http/http.dart' as http;
import '../config.dart';
import '../models/playlist.dart';
import 'auth_http_client.dart';

class PlaylistService {
  final String baseUrl;
  final AuthHttpClient _client;

  PlaylistService({String? baseUrl, AuthHttpClient? client})
      : baseUrl = baseUrl ?? AppConfig.apiBaseUrl,
        _client = client ?? AuthHttpClient.shared;

  String? coverImageUrl(Playlist playlist) {
    final cover = playlist.coverImage;
    if (cover == null || !cover.startsWith('/')) return cover;
    // Uploaded covers keep the same path and are cached for a year.
    final url = Uri.parse('$baseUrl$cover');
    return url.replace(queryParameters: {
      ...url.queryParameters,
      'v': playlist.updatedAt.microsecondsSinceEpoch.toString(),
    }).toString();
  }

  Future<List<Playlist>> getAllPlaylists() async {
    final response = await _client.get(Uri.parse('$baseUrl/playlists'));
    if (response.statusCode != 200) {
      throw Exception('Failed to load playlists: ${response.statusCode}');
    }
    final Map<String, dynamic> data = jsonDecode(response.body);
    return data.values.map((json) => Playlist.fromJson(json)).toList();
  }

  Future<Playlist?> getPlaylist(String id) async {
    try {
      final response = await _client.get(Uri.parse('$baseUrl/playlists/$id'));
      if (response.statusCode == 200) {
        return Playlist.fromJson(jsonDecode(response.body));
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  Future<Playlist> createPlaylist(String name) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/playlists'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'name': name}),
    );

    if (response.statusCode == 200) {
      return Playlist.fromJson(jsonDecode(response.body));
    } else {
      throw Exception('Failed to create playlist: ${response.statusCode}');
    }
  }

  Future<void> savePlaylist(Playlist playlist) async {
    await createPlaylist(playlist.name);
  }

  Future<void> updatePlaylist(String id, String name) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/playlists/$id'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'name': name}),
    );

    if (response.statusCode != 200) {
      throw Exception('Failed to update playlist: ${response.statusCode}');
    }
  }

  Future<void> deletePlaylist(String id) async {
    final response = await _client.delete(Uri.parse('$baseUrl/playlists/$id'));
    if (response.statusCode != 200) {
      throw Exception('Failed to delete playlist');
    }
  }

  Future<void> addTrackToPlaylist(
      String playlistId, PlaylistTrack track) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/playlists/$playlistId/songs'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode(track.toJson()),
    );

    if (response.statusCode != 200) {
      throw Exception('Failed to add track: ${response.statusCode}');
    }
  }

  Future<void> removeTrackFromPlaylist(
      String playlistId, String trackId) async {
    final response = await _client.delete(
      Uri.parse(
          '$baseUrl/playlists/$playlistId/songs/${Uri.encodeComponent(trackId)}'),
    );

    if (response.statusCode != 200) {
      throw Exception('Failed to remove track: ${response.statusCode}');
    }
  }

  Future<void> setVisibility(String playlistId, bool isPublic) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/playlists/$playlistId/visibility'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'isPublic': isPublic}),
    );

    if (response.statusCode != 200) {
      throw Exception('Failed to update visibility: ${response.statusCode}');
    }
  }

  Future<void> updatePlaylistCover(
      String playlistId, String? coverImageUrl) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/playlists/$playlistId/cover'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'coverImage': coverImageUrl}),
    );

    if (response.statusCode != 200) {
      throw Exception('Failed to update cover: ${response.statusCode}');
    }
  }

  Future<void> uploadPlaylistCover(
      String playlistId, List<int> imageBytes, String filename) async {
    // Phone cameras and browser pickers can supply a missing or stale suffix.
    // The API validates the MIME type and uses the suffix to serve the cover.
    final subtype = switch (imageBytes) {
      [0xff, 0xd8, 0xff, ...] => 'jpeg',
      [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, ...] => 'png',
      [0x47, 0x49, 0x46, 0x38, 0x37 || 0x39, 0x61, ...] => 'gif',
      [0x52, 0x49, 0x46, 0x46, _, _, _, _, 0x57, 0x45, 0x42, 0x50, ...] =>
        'webp',
      _ =>
        throw const FormatException('Choose a JPEG, PNG, GIF or WebP image.'),
    };
    final extension = subtype == 'jpeg' ? 'jpg' : subtype;
    final request = _client.multipartRequest(
      'POST',
      Uri.parse('$baseUrl/playlists/$playlistId/cover/upload'),
    );

    final file = http.MultipartFile.fromBytes(
      'file',
      imageBytes,
      filename:
          filename.endsWith('.$extension') ? filename : 'cover.$extension',
      contentType: http.MediaType('image', subtype),
    );
    request.files.add(file);

    final response = await _client.sendMultipart(request);

    if (response.statusCode != 200) {
      final errorBody = response.body;
      throw Exception(
          'Failed to upload cover: ${response.statusCode} - $errorBody');
    }
  }
}

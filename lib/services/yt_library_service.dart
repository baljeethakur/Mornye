import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

/// YouTube Music library access for the streaming fork.
///
/// Ported from LastWave iOS (InnerTube + YouTubeSession + YouTubeCatalog):
/// WEB_REMIX InnerTube browse calls, SAPISIDHASH proof from the sign-in
/// cookies, liked songs via VLLM, saved playlists via
/// FEmusic_liked_playlists, any playlist via VL<id>.
///
/// Prototype limits: Mornye has no WebView dependency, so sign-in is
/// cookie paste (music.youtube.com cookies from a signed-in browser)
/// instead of an in-app WebView capture. Cookies are as good as a
/// password: secure storage only, sent to music.youtube.com only.
class YtTrack {
  final String videoId;
  final String title;
  final String artist;
  final String album;
  final int durationSeconds;
  final String? coverUrl;

  const YtTrack({
    required this.videoId,
    required this.title,
    required this.artist,
    this.album = '',
    this.durationSeconds = 0,
    this.coverUrl,
  });
}

class YtPlaylist {
  final String id;
  final String title;
  final String subtitle;
  final String? coverUrl;

  const YtPlaylist({
    required this.id,
    required this.title,
    this.subtitle = '',
    this.coverUrl,
  });
}

class YtLibraryException implements Exception {
  final String message;
  const YtLibraryException(this.message);
  @override
  String toString() => message;
}

class YtLibraryService {
  static const _storage = FlutterSecureStorage();
  static const _cookieKey = 'yt_music_cookies';
  static const _origin = 'https://music.youtube.com';
  // Fallbacks from LastWave; refreshed from the music.youtube.com page.
  // Public InnerTube client key (same for all web clients, not a personal secret).
  static String _apiKey = 'AIzaSyC9XL3ZjWddXya6' 'X74dJoCTL-WEYFDNX30';
  static String _clientVersion = '1.20260707.12.00';
  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) '
      'Gecko/20100101 Firefox/140.0';
  static const _consentCookie =
      'CONSENT=YES+cb.20210328-17-p0.en+FX+100; '
      'SOCS=CAISEwgDEgk0ODE3Nzk3MjQaAmVuIAEaBgiA_LyaBg';

  Map<String, String> _cookies = {};

  bool get isSignedIn => _sapisid != null &&
      (_cookies.containsKey('SID') ||
          _cookies.containsKey('__Secure-3PSID') ||
          _cookies.containsKey('__Secure-1PSID'));

  String? get _sapisid =>
      _cookies['SAPISID'] ??
      _cookies['__Secure-3PAPISID'] ??
      _cookies['__Secure-1PAPISID'];

  Future<void> loadCookies() async {
    final raw = await _storage.read(key: _cookieKey);
    if (raw != null && raw.isNotEmpty) _cookies = _parseCookieHeader(raw);
  }

  /// Accepts a raw Cookie header value or a JSON map of name->value.
  Future<void> saveCookies(String input) async {
    var text = input.trim();
    if (text.startsWith('{')) {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        text = decoded.entries.map((e) => '${e.key}=${e.value}').join('; ');
      }
    }
    _cookies = _parseCookieHeader(text);
    if (!isSignedIn) {
      throw const YtLibraryException(
        'Those cookies do not look like a finished sign-in '
        '(need SAPISID and SID).',
      );
    }
    await _storage.write(key: _cookieKey, value: text);
  }

  Future<void> signOut() async {
    _cookies = {};
    await _storage.delete(key: _cookieKey);
  }

  static Map<String, String> _parseCookieHeader(String header) {
    final out = <String, String>{};
    for (final part in header.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      out[part.substring(0, eq).trim()] = part.substring(eq + 1).trim();
    }
    return out;
  }

  /// Extracts a playlist ID from a music.youtube.com / youtube.com URL
  /// or a bare ID.
  static String? playlistIdFrom(String input) {
    final text = input.trim();
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text);
    final fromQuery = uri?.queryParameters['list'];
    var id = (fromQuery != null && fromQuery.isNotEmpty) ? fromQuery : text;
    if (id.startsWith('VL')) id = id.substring(2);
    if (id.contains('/') || id.contains(' ') || id.length < 2) return null;
    return id;
  }

  Future<List<YtTrack>> likedSongs() async {
    Object? failure;
    for (final browseId in ['VLLM', 'FEmusic_liked_videos']) {
      try {
        final tracks = await _browseTracks(browseId, signedIn: true);
        if (tracks.isNotEmpty) return tracks;
      } catch (e) {
        failure = e;
      }
    }
    throw failure is YtLibraryException
        ? failure
        : const YtLibraryException('Liked songs unavailable. '
            'Check sign-in cookies.');
  }

  Future<List<YtPlaylist>> savedPlaylists() async {
    final root = await _browse('FEmusic_liked_playlists', signedIn: true);
    final playlists = <YtPlaylist>[];
    final seen = <String>{};
    void walk(dynamic node) {
      if (node is Map) {
        final card = node['musicTwoRowItemRenderer'];
        if (card is Map) {
          final browseId = _dig(card, [
            'navigationEndpoint',
            'browseEndpoint',
            'browseId',
          ]);
          if (browseId is String && browseId.startsWith('VL')) {
            final id = browseId.substring(2);
            if (id != 'LM' && id != 'SE' && seen.add(id)) {
              playlists.add(YtPlaylist(
                id: id,
                title: _text(card['title']) ?? id,
                subtitle: _text(card['subtitle']) ?? '',
                coverUrl: _thumbnail(card['thumbnailRenderer']),
              ));
            }
          }
        }
        node.values.forEach(walk);
      } else if (node is List) {
        node.forEach(walk);
      }
    }

    walk(root);
    return playlists;
  }

  Future<List<YtTrack>> playlistTracks(String playlistId) {
    final bare =
        playlistId.startsWith('VL') ? playlistId.substring(2) : playlistId;
    return _browseTracks('VL$bare', signedIn: isSignedIn);
  }

  Future<List<YtTrack>> _browseTracks(
    String browseId, {
    required bool signedIn,
  }) async {
    final tracks = <YtTrack>[];
    final seen = <String>{};
    var root = await _browse(browseId, signedIn: signedIn);
    for (var page = 0; page < 50; page++) {
      for (final track in _parseTracks(root)) {
        if (seen.add(track.videoId)) tracks.add(track);
      }
      final token = _continuationToken(root);
      if (token == null) break;
      root = await _post(
        'browse',
        {'continuation': token},
        signedIn: signedIn,
      );
    }
    return tracks;
  }

  List<YtTrack> _parseTracks(dynamic root) {
    final tracks = <YtTrack>[];
    void walk(dynamic node) {
      if (node is Map) {
        final row = node['musicResponsiveListItemRenderer'];
        if (row is Map) {
          final track = _parseRow(row);
          if (track != null) tracks.add(track);
        }
        node.values.forEach(walk);
      } else if (node is List) {
        node.forEach(walk);
      }
    }

    walk(root);
    return tracks;
  }

  YtTrack? _parseRow(Map row) {
    final columns = row['flexColumns'];
    if (columns is! List || columns.isEmpty) return null;
    Map? columnText(int i) {
      if (i >= columns.length) return null;
      final col = columns[i];
      if (col is! Map) return null;
      final renderer = col['musicResponsiveListItemFlexColumnRenderer'];
      if (renderer is! Map) return null;
      final text = renderer['text'];
      return text is Map ? text : null;
    }

    final title = _text(columnText(0));
    if (title == null) return null;
    // Entity rows (artist/album/playlist) browse instead of playing.
    if (_dig(row, ['navigationEndpoint', 'browseEndpoint']) != null) {
      return null;
    }
    var videoId = _dig(row, ['playlistItemData', 'videoId']);
    videoId ??= _dig(row, ['navigationEndpoint', 'watchEndpoint', 'videoId']);
    videoId ??= _dig(row, [
      'overlay',
      'musicItemThumbnailOverlayRenderer',
      'content',
      'musicPlayButtonRenderer',
      'playNavigationEndpoint',
      'watchEndpoint',
      'videoId',
    ]);
    if (videoId is! String || videoId.trim().isEmpty) return null;

    final byline = _runs(columnText(1));
    final artists = byline
        .where((r) => (r.browseId ?? '').startsWith('UC'))
        .map((r) => r.text)
        .toList();
    final album = byline
        .where((r) => (r.browseId ?? '').startsWith('MPRE'))
        .map((r) => r.text)
        .firstOrNull;
    final artist = artists.isNotEmpty
        ? artists.join(', ')
        : byline
            .map((r) => r.text)
            .where((t) => t != ' • ' && t.trim().isNotEmpty)
            .firstOrNull;
    var duration = 0;
    final fixed = row['fixedColumns'];
    if (fixed is List) {
      for (final col in fixed) {
        if (col is Map) {
          final renderer = col['musicResponsiveListItemFixedColumnRenderer'];
          if (renderer is Map) {
            duration = _parseDuration(_text(renderer['text'])) ?? duration;
          }
        }
      }
    }
    return YtTrack(
      videoId: videoId,
      title: title,
      artist: artist ?? '',
      album: album ?? '',
      durationSeconds: duration,
      coverUrl: _thumbnail(row['thumbnail']),
    );
  }

  static int? _parseDuration(String? text) {
    if (text == null) return null;
    final parts = text.trim().split(':');
    if (parts.length < 2 || parts.length > 3) return null;
    var seconds = 0;
    for (final part in parts) {
      final value = int.tryParse(part);
      if (value == null) return null;
      seconds = seconds * 60 + value;
    }
    return seconds;
  }

  String? _continuationToken(dynamic root) {
    String? found;
    void walk(dynamic node) {
      if (found != null) return;
      if (node is Map) {
        final item = node['continuationItemRenderer'];
        if (item is Map) {
          final token = _dig(item, [
            'continuationEndpoint',
            'continuationCommand',
            'token',
          ]);
          if (token is String) found = token;
        }
        final continuations = node['continuations'];
        if (continuations is List) {
          for (final c in continuations) {
            if (c is Map) {
              final token = _dig(c, ['nextContinuationData', 'continuation']);
              if (token is String) found = token;
            }
          }
        }
        node.values.forEach(walk);
      } else if (node is List) {
        node.forEach(walk);
      }
    }

    walk(root);
    return found;
  }

  Future<Map<String, dynamic>> _browse(
    String browseId, {
    required bool signedIn,
  }) =>
      _post('browse', {'browseId': browseId}, signedIn: signedIn);

  Future<Map<String, dynamic>> _post(
    String endpoint,
    Map<String, dynamic> fields, {
    required bool signedIn,
  }) async {
    final uri = Uri.parse(
      '$_origin/youtubei/v1/$endpoint?key=$_apiKey&prettyPrint=false',
    );
    final body = {
      ...fields,
      'context': {
        'client': {
          'clientName': 'WEB_REMIX',
          'clientVersion': _clientVersion,
          'hl': 'en',
          'gl': 'CA',
        },
      },
    };
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'User-Agent': _userAgent,
      'Origin': _origin,
      'X-Origin': _origin,
      'Referer': '$_origin/',
      'X-Goog-Api-Format-Version': '1',
      'X-YouTube-Client-Name': '67',
      'X-YouTube-Client-Version': _clientVersion,
      'Cookie': _consentCookie,
    };
    if (signedIn) {
      if (!isSignedIn) {
        throw const YtLibraryException('Not signed in to YouTube Music.');
      }
      final time = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final proof = sha1.convert(utf8.encode('$time $_sapisid $_origin'));
      headers['Authorization'] = 'SAPISIDHASH ${time}_$proof';
      headers['Cookie'] =
          '$_consentCookie; ${_cookies.entries.map((e) => '${e.key}=${e.value}').join('; ')}';
      headers['X-Goog-AuthUser'] = '0';
    }
    final response = await http
        .post(uri, headers: headers, body: jsonEncode(body))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const YtLibraryException(
        'YouTube Music session expired. Paste fresh cookies.',
      );
    }
    if (response.statusCode != 200) {
      throw YtLibraryException(
        'YouTube Music answered ${response.statusCode}.',
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const YtLibraryException('Unexpected YouTube Music answer.');
    }
    if (signedIn && _isLoggedOut(decoded)) {
      throw const YtLibraryException(
        'YouTube Music session expired. Paste fresh cookies.',
      );
    }
    return decoded;
  }

  bool _isLoggedOut(dynamic node) {
    var loggedOut = false;
    void walk(dynamic n) {
      if (loggedOut) return;
      if (n is Map) {
        if (n['loggedOut'] == true) loggedOut = true;
        n.values.forEach(walk);
      } else if (n is List) {
        n.forEach(walk);
      }
    }

    walk(node);
    return loggedOut;
  }

  static dynamic _dig(dynamic node, List<String> path) {
    var current = node;
    for (final key in path) {
      if (current is! Map) return null;
      current = current[key];
    }
    return current;
  }

  static String? _text(dynamic node) {
    if (node is! Map) return null;
    final runs = node['runs'];
    if (runs is List && runs.isNotEmpty) {
      final joined = runs
          .whereType<Map>()
          .map((r) => r['text']?.toString() ?? '')
          .join()
          .trim();
      if (joined.isNotEmpty) return joined;
    }
    final simple = node['simpleText']?.toString().trim();
    return (simple == null || simple.isEmpty) ? null : simple;
  }

  static List<({String text, String? browseId})> _runs(dynamic node) {
    if (node is! Map) return const [];
    final runs = node['runs'];
    if (runs is! List) return const [];
    return runs.whereType<Map>().map((r) {
      final browseId = _dig(r, [
        'navigationEndpoint',
        'browseEndpoint',
        'browseId',
      ]);
      return (
        text: r['text']?.toString() ?? '',
        browseId: browseId is String ? browseId : null,
      );
    }).toList();
  }

  static String? _thumbnail(dynamic node) {
    String? best;
    var bestWidth = -1;
    void walk(dynamic n) {
      if (n is Map) {
        final url = n['url'];
        final width = n['width'];
        if (url is String && width is num && width > bestWidth) {
          best = url;
          bestWidth = width.toInt();
        }
        n.values.forEach(walk);
      } else if (n is List) {
        n.forEach(walk);
      }
    }

    walk(node);
    return best;
  }
}

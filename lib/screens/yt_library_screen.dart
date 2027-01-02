import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mornye/models/track.dart';
import 'package:mornye/providers/extension_provider.dart';
import 'package:mornye/providers/music_player_provider.dart';
import 'package:mornye/providers/settings_provider.dart';
import 'package:mornye/services/platform_bridge.dart';
import 'package:mornye/services/playable_media.dart';
import 'package:mornye/services/stream_proxy.dart';
import 'package:mornye/services/stream_resolver.dart';
import 'package:mornye/services/yt_library_service.dart';
import 'package:mornye/widgets/app_snack_bar.dart';

/// YouTube Music library (streaming fork prototype): liked songs and
/// saved playlists from the signed-in account, plus playlist URL import.
/// Tapping a song matches it on the download/stream provider (Qobuz
/// first when installed) and streams it through the same resolve path
/// as the search StreamButton. No download, no YT audio.
class YtLibraryScreen extends ConsumerStatefulWidget {
  const YtLibraryScreen({super.key});

  @override
  ConsumerState<YtLibraryScreen> createState() => _YtLibraryScreenState();
}

class _YtLibraryScreenState extends ConsumerState<YtLibraryScreen> {
  final _service = YtLibraryService();
  List<YtPlaylist> _playlists = const [];
  List<YtTrack> _tracks = const [];
  String _tracksTitle = 'Liked Music';
  bool _loading = false;
  String? _error;
  String? _resolvingVideoId;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    await _service.loadCookies();
    if (_service.isSignedIn) await _sync();
    if (mounted) setState(() {});
  }

  Future<void> _sync() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final playlists = await _service.savedPlaylists();
      final liked = await _service.likedSongs();
      if (!mounted) return;
      setState(() {
        _playlists = playlists;
        _tracks = liked;
        _tracksTitle = 'Liked Music';
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openPlaylist(YtPlaylist playlist) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final tracks = await _service.playlistTracks(playlist.id);
      if (!mounted) return;
      setState(() {
        _tracks = tracks;
        _tracksTitle = playlist.title;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<String?> _prompt(String title, String hint) async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          maxLines: 4,
          decoration: InputDecoration(hintText: hint),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _signInWeb() async {
    try {
      final cookies = await PlatformBridge.ytMusicSignIn();
      if (cookies == null || cookies.trim().isEmpty) return;
      await _service.saveCookies(cookies);
      await _sync();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _signIn() async {
    final input = await _prompt(
      'YouTube Music cookies',
      'Paste Cookie header from music.youtube.com (signed in)',
    );
    if (input == null || input.trim().isEmpty) return;
    try {
      await _service.saveCookies(input);
      await _sync();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _importPlaylist() async {
    final input = await _prompt(
      'Import playlist',
      'music.youtube.com playlist URL or ID',
    );
    if (input == null) return;
    final id = YtLibraryService.playlistIdFrom(input);
    if (id == null) {
      setState(() => _error = 'No playlist ID in that text.');
      return;
    }
    await _openPlaylist(YtPlaylist(id: id, title: 'Imported playlist'));
  }

  Future<void> _play(YtTrack yt) async {
    if (_resolvingVideoId != null) return;
    setState(() => _resolvingVideoId = yt.videoId);
    try {
      final results = await PlatformBridge.searchTracksWithMetadataProviders(
        '${yt.title} ${yt.artist}',
        limit: 10,
        includeExtensions: true,
      );
      final candidates = <Track>[];
      for (final raw in results) {
        try {
          candidates.add(Track.fromBackendMap(raw));
        } catch (_) {
          // Skip unparseable rows, same as search.
        }
      }
      if (candidates.isEmpty) {
        throw StateError('No match for "${yt.title}" on providers.');
      }
      final track = _bestMatch(yt, candidates);
      final settings = ref.read(settingsProvider);
      final resolved = await resolveStreamWithFallback(
        track: track,
        extensionState: ref.read(extensionProvider),
        quality: settings.audioQuality,
        browserMode: settings.extensionVerificationBrowserMode,
        songLinkRegion: settings.songLinkRegion,
      );
      await ref.read(musicPlayerControllerProvider).playSingle(
            PlayableMedia(
              id: 'yt-stream:${yt.videoId}',
              source: await StreamProxy.playableSource(
                resolved.url,
                resolved.headers,
              ),
              format: StreamProxy.streamFormat(resolved.url),
              title: track.name,
              artist: track.artistName,
              album: track.albumName,
              albumArtist: track.albumArtist,
              artUri: track.coverUrl ?? yt.coverUrl,
              duration: track.duration > 0
                  ? Duration(seconds: track.duration)
                  : null,
              explicit: track.explicit == true,
              displayMetadata: {'stream_service': resolved.service},
            ),
          );
    } catch (e) {
      if (!mounted) return;
      final message = e is StateError ? e.message : '$e';
      showAppSnackBar(context, content: Text('Stream failed: $message'));
    } finally {
      if (mounted) setState(() => _resolvingVideoId = null);
    }
  }

  Track _bestMatch(YtTrack yt, List<Track> candidates) {
    String norm(String s) =>
        s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    final title = norm(yt.title);
    final artist = norm(yt.artist);
    Track? best;
    var bestScore = -1 << 30;
    for (final c in candidates) {
      var score = 0;
      if (norm(c.name) == title) score += 100;
      if (norm(c.name).contains(title) || title.contains(norm(c.name))) {
        score += 40;
      }
      if (artist.isNotEmpty && norm(c.artistName).contains(artist)) {
        score += 50;
      }
      if (yt.durationSeconds > 0 && c.duration > 0) {
        final diff = (c.duration - yt.durationSeconds).abs();
        if (diff <= 3) score += 30;
        if (diff > 30) score -= 60;
      }
      if (score > bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best ?? candidates.first;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('YouTube Music Library'),
        actions: [
          IconButton(
            icon: const Icon(Icons.link),
            tooltip: 'Import playlist URL',
            onPressed: _importPlaylist,
          ),
          if (_service.isSignedIn)
            IconButton(
              icon: const Icon(Icons.sync),
              tooltip: 'Sync library',
              onPressed: _loading ? null : _sync,
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              children: [
                if (!_service.isSignedIn)
                  ListTile(
                    leading: const Icon(Icons.login),
                    title: const Text('Sign in to YouTube Music'),
                    subtitle: const Text(
                      'Sign in with Google in the app. Liked songs '
                      'and playlists then sync here.',
                    ),
                    trailing: TextButton(
                      onPressed: _signIn,
                      child: const Text('Paste cookies'),
                    ),
                    onTap: _signInWeb,
                  )
                else
                  ListTile(
                    leading: const Icon(Icons.check_circle_outline),
                    title: const Text('Signed in'),
                    subtitle: const Text('Tap to sign in again'),
                    trailing: TextButton(
                      onPressed: () async {
                        await _service.signOut();
                        if (mounted) {
                          setState(() {
                            _playlists = const [];
                            _tracks = const [];
                          });
                        }
                      },
                      child: const Text('Sign out'),
                    ),
                    onTap: _signInWeb,
                  ),
                if (_error != null)
                  ListTile(
                    leading: const Icon(Icons.error_outline),
                    title: Text(_error!),
                  ),
                if (_playlists.isNotEmpty) ...[
                  const ListTile(title: Text('Playlists')),
                  for (final playlist in _playlists)
                    ListTile(
                      leading: const Icon(Icons.queue_music),
                      title: Text(playlist.title),
                      subtitle: playlist.subtitle.isEmpty
                          ? null
                          : Text(playlist.subtitle),
                      onTap: () => _openPlaylist(playlist),
                    ),
                ],
                if (_tracks.isNotEmpty) ...[
                  ListTile(title: Text(_tracksTitle)),
                  for (final track in _tracks)
                    ListTile(
                      leading: track.coverUrl == null
                          ? const Icon(Icons.music_note)
                          : Image.network(
                              track.coverUrl!,
                              width: 48,
                              height: 48,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) =>
                                  const Icon(Icons.music_note),
                            ),
                      title: Text(track.title),
                      subtitle: Text(
                        track.album.isEmpty
                            ? track.artist
                            : '${track.artist} • ${track.album}',
                      ),
                      trailing: _resolvingVideoId == track.videoId
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.stream_rounded),
                      onTap: () => _play(track),
                    ),
                ],
              ],
            ),
    );
  }
}

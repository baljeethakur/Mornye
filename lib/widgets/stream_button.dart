import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mornye/l10n/l10n.dart';
import 'package:mornye/models/extension.dart';
import 'package:mornye/models/track.dart';
import 'package:mornye/providers/extension_provider.dart';
import 'package:mornye/providers/music_player_provider.dart';
import 'package:mornye/providers/settings_provider.dart';
import 'package:mornye/services/platform_bridge.dart';
import 'package:mornye/services/playable_media.dart';
import 'package:mornye/theme/mornye_icons.dart';
import 'package:mornye/widgets/app_icon_button.dart';
import 'package:mornye/widgets/app_loading_indicator.dart';
import 'package:mornye/widgets/app_snack_bar.dart';

/// Streams a catalog song in the built-in player without downloading it:
/// the backend resolves the provider's media URL (the same resolution a
/// download performs) and hands it back instead of transferring the file.
///
/// Prototype scope: one song at a time, no queue-next resolution, and any
/// headers the provider asked for are not applied to playback yet.
class StreamButton extends ConsumerStatefulWidget {
  final Track track;
  final double size;

  const StreamButton({super.key, required this.track, this.size = 24});

  @override
  ConsumerState<StreamButton> createState() => _StreamButtonState();
}

class _StreamButtonState extends ConsumerState<StreamButton> {
  bool _resolving = false;

  Future<void> _stream() async {
    if (_resolving) return;
    final track = widget.track;
    final settings = ref.read(settingsProvider);
    final service = resolveEffectiveDownloadService(
      settings.defaultService,
      ref.read(extensionProvider),
      recommendedService: track.source,
    );
    if (service.isEmpty) {
      showAppSnackBar(
        context,
        content: Text(context.l10n.extensionsNoDownloadProvider),
      );
      return;
    }
    final player = ref.read(musicPlayerControllerProvider);
    setState(() => _resolving = true);
    try {
      final resolved = await PlatformBridge.resolveStreamUrl(
        track: track,
        service: service,
        quality: settings.audioQuality,
        songLinkRegion: settings.songLinkRegion,
      );
      final media = PlayableMedia(
        id: 'stream:${track.id}',
        source: resolved.url,
        title: track.name,
        artist: track.artistName,
        album: track.albumName,
        albumArtist: track.albumArtist,
        trackNumber: track.trackNumber,
        discNumber: track.discNumber,
        artUri: track.coverUrl,
        duration: track.duration > 0
            ? Duration(seconds: track.duration)
            : null,
        explicit: track.explicit == true,
        genre: track.genre,
        displayMetadata: {'stream_service': service},
      );
      await player.playSingle(media);
    } catch (error) {
      if (!mounted) return;
      final message = error is StateError ? error.message : '$error';
      showAppSnackBar(context, content: Text('Stream failed: $message'));
    } finally {
      if (mounted) setState(() => _resolving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AppIconButton(
      iconSize: widget.size,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      icon: _resolving
          ? AppLoadingIndicator(
              size: widget.size * 0.7,
              strokeWidth: 2,
              color: colorScheme.primary,
            )
          : Icon(
              context.adaptiveIcon(Icons.stream_rounded),
              color: colorScheme.primary,
            ),
      tooltip: 'Stream full song',
      onPressed: _resolving ? null : _stream,
    );
  }
}

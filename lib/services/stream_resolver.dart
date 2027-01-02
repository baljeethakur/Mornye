import 'package:mornye/controllers/extension_auth_launcher.dart';
import 'package:mornye/models/extension.dart';
import 'package:mornye/models/track.dart';
import 'package:mornye/services/platform_bridge.dart';
import 'package:mornye/services/stream_proxy.dart';

/// A resolved stream plus the provider that produced it.
typedef ResolvedStream = ({
  String url,
  Map<String, String> headers,
  String service,
});

typedef StreamUrlResolver =
    Future<({String url, Map<String, String> headers})> Function(
      String service,
    );

/// Providers whose lossless output is FLAC the player opens directly.
/// Qobuz/Tidal/Deezer resolve to FLAC; Apple/Amazon resolve to MP4
/// containers that may hold Atmos (ec-3) the iOS player rejects with
/// "format can't be played: M4A", so they stream last.
int streamProviderTier(Extension provider) {
  final key = '${provider.id} ${provider.name} ${provider.displayName}'
      .toLowerCase();
  if (key.contains('qobuz') ||
      key.contains('tidal') ||
      key.contains('deezer')) {
    return 0;
  }
  if (key.contains('apple') || key.contains('amazon')) return 2;
  return 1;
}

/// Download providers in streaming order: FLAC providers first, then the
/// rest in the user's priority order, MP4/Atmos-risk providers last.
List<Extension> orderedStreamProviders(ExtensionState extensionState) {
  final providers = extensionState.downloadProviders();
  final indexed = providers.indexed.toList()
    ..sort((a, b) {
      final tier = streamProviderTier(a.$2).compareTo(
        streamProviderTier(b.$2),
      );
      return tier != 0 ? tier : a.$1.compareTo(b.$1);
    });
  return [for (final entry in indexed) entry.$2];
}

/// Whether a resolved [url] is an MP4-family container, which may hold
/// Atmos the player cannot open. Such a stream is only used when no
/// provider resolves a directly playable format.
bool isMp4FamilyStream(String url) => StreamProxy.streamFormat(url) == 'm4a';

/// Resolves a stream for [track], trying providers in streaming order.
///
/// A verification-required failure opens the same verification flow a
/// download uses (once per chain) and retries, so streaming never needs a
/// download first just to verify. An MP4-family result is held back while
/// untried providers remain, in case one resolves FLAC instead; it is
/// returned only when nothing better resolves. Throws the last error when
/// every provider fails.
Future<ResolvedStream> resolveStreamWithFallback({
  required Track track,
  required ExtensionState extensionState,
  required String quality,
  required String browserMode,
  String songLinkRegion = 'US',
  StreamUrlResolver? resolver,
  Future<bool> Function(String extensionId)? verify,
}) async {
  final providers = orderedStreamProviders(extensionState);
  if (providers.isEmpty) {
    throw StateError('No stream provider installed (add Qobuz).');
  }
  final resolve =
      resolver ??
      (service) => PlatformBridge.resolveStreamUrl(
        track: track,
        service: service,
        quality: quality,
        songLinkRegion: songLinkRegion,
      );

  var verificationAttempted = false;
  Future<bool> verifyOnce(String extensionId) async {
    if (verificationAttempted) return false;
    verificationAttempted = true;
    return (verify ??
        (id) => openVerificationAndAwaitGrant(id, browserMode: browserMode))(
      extensionId,
    );
  }

  ResolvedStream? mp4Fallback;
  Object? lastError;
  for (final provider in providers) {
    try {
      final resolved = await runExtensionOperationWithVerificationRetry(
        extensionId: provider.id,
        browserMode: browserMode,
        operation: () => resolve(provider.id),
        verify: () => verifyOnce(provider.id),
      );
      final stream = (
        url: resolved.url,
        headers: resolved.headers,
        service: provider.id,
      );
      if (!isMp4FamilyStream(resolved.url)) return stream;
      mp4Fallback ??= stream;
    } catch (error) {
      lastError = error;
    }
  }
  if (mp4Fallback != null) return mp4Fallback;
  throw lastError ?? StateError('Could not resolve a stream URL');
}

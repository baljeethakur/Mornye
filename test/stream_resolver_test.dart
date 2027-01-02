import 'package:flutter_test/flutter_test.dart';
import 'package:mornye/models/extension.dart';
import 'package:mornye/models/track.dart';
import 'package:mornye/services/stream_resolver.dart';

Extension provider(String id) => Extension(
  id: id,
  name: id,
  displayName: id,
  version: '1',
  description: '',
  enabled: true,
  status: 'loaded',
  hasDownloadProvider: true,
);

const track = Track(
  id: '1',
  name: 'Song',
  artistName: 'Artist',
  albumName: 'Album',
  duration: 200,
);

void main() {
  test('FLAC providers stream before Apple/Amazon', () {
    final state = ExtensionState(
      extensions: [
        provider('apple-music'),
        provider('amazon'),
        provider('qobuz-web'),
        provider('jiosaavn'),
        provider('tidal-web'),
      ],
    );
    expect(
      orderedStreamProviders(state).map((e) => e.id),
      ['qobuz-web', 'tidal-web', 'jiosaavn', 'apple-music', 'amazon'],
    );
  });

  test('MP4 result is held back for a FLAC provider', () async {
    final state = ExtensionState(
      extensions: [provider('apple-music'), provider('qobuz-web')],
    );
    final resolved = await resolveStreamWithFallback(
      track: track,
      extensionState: state,
      quality: 'LOSSLESS',
      browserMode: 'in_app_first',
      resolver: (service) async => (
        url: service == 'qobuz-web'
            ? 'https://cdn.example/a.flac'
            : 'https://cdn.example/a.mp4',
        headers: const {},
      ),
    );
    expect(resolved.service, 'qobuz-web');
  });

  test('MP4 result is used when nothing else resolves', () async {
    final state = ExtensionState(
      extensions: [provider('qobuz-web'), provider('apple-music')],
    );
    final resolved = await resolveStreamWithFallback(
      track: track,
      extensionState: state,
      quality: 'LOSSLESS',
      browserMode: 'in_app_first',
      resolver: (service) async {
        if (service == 'qobuz-web') throw StateError('not found');
        return (url: 'https://cdn.example/a.m4a', headers: const {});
      },
    );
    expect(resolved.service, 'apple-music');
  });

  test('verification opens once and the resolve retries', () async {
    final state = ExtensionState(extensions: [provider('qobuz-web')]);
    var attempts = 0;
    var verifications = 0;
    final resolved = await resolveStreamWithFallback(
      track: track,
      extensionState: state,
      quality: 'LOSSLESS',
      browserMode: 'in_app_first',
      resolver: (service) async {
        attempts++;
        if (attempts == 1) {
          throw StateError('Verification required before download');
        }
        return (url: 'https://cdn.example/a.flac', headers: const {});
      },
      verify: (id) async {
        verifications++;
        return true;
      },
    );
    expect(resolved.service, 'qobuz-web');
    expect(attempts, 2);
    expect(verifications, 1);
  });
}

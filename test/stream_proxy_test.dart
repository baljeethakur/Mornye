import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mornye/services/stream_proxy.dart';

void main() {
  test('MP4 audio containers count as M4A', () {
    expect(StreamProxy.streamFormat('https://cdn.example/a.mp4?sig=1'), 'm4a');
    expect(StreamProxy.streamFormat('https://cdn.example/a.MOV'), 'm4a');
    expect(StreamProxy.streamFormat('https://cdn.example/a.flac'), 'flac');
    expect(StreamProxy.streamFormat('https://cdn.example/stream'), isNull);
  });

  test('plain FLAC without headers is not proxied', () async {
    const url = 'https://cdn.example/a.flac';
    expect(await StreamProxy.playableSource(url, const {}), url);
  });

  test('proxy applies provider headers, ranges and audio type', () async {
    String? seenReferer;
    String? seenRange;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      seenReferer = request.headers.value('referer');
      seenRange = request.headers.value(HttpHeaders.rangeHeader);
      final body = List<int>.generate(100, (i) => i);
      if (seenRange == 'bytes=10-19') {
        request.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 10-19/100')
          ..contentLength = 10
          ..add(body.sublist(10, 20));
      } else {
        request.response
          ..contentLength = body.length
          ..add(body);
      }
      await request.response.close();
    });

    final source = await StreamProxy.playableSource(
      'http://127.0.0.1:${upstream.port}/song.mp4?sig=secret',
      const {'Referer': 'https://provider.example/'},
    );
    expect(source, endsWith('/stream.m4a'));
    expect(source, isNot(contains('secret')));

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(Uri.parse(source));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=10-19');
    final response = await request.close();
    final bytes = await response.fold<List<int>>([], (a, b) => a..addAll(b));

    expect(response.statusCode, HttpStatus.partialContent);
    expect(response.headers.contentType?.mimeType, 'audio/mp4');
    expect(bytes, List<int>.generate(10, (i) => i + 10));
    expect(seenReferer, 'https://provider.example/');
    expect(seenRange, 'bytes=10-19');
  });
}

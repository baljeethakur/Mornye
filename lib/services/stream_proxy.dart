import 'dart:async';
import 'dart:io';
import 'dart:math';

/// Loopback proxy for a resolved provider stream.
///
/// AVPlayer (and the FFmpeg FLAC-copy fallback) cannot send the headers a
/// provider asked for, and it treats a bare `.mp4` URL as video even when
/// the container holds ALAC/AAC audio. Serving the stream from loopback
/// fixes both: the proxy applies the provider headers upstream, forwards
/// Range requests so playback still streams and seeks, and presents MP4
/// audio containers as `.m4a` with an audio content type.
///
/// One stream at a time (the streaming prototype plays single songs); a
/// new stream replaces the previous upstream. The server stays up for the
/// app session so a paused song can resume.
class StreamProxy {
  StreamProxy._(this._server, this._client);

  final HttpServer _server;
  final HttpClient _client;
  final String _token = List.generate(
    24,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Uri? _upstream;
  Map<String, String> _headers = const {};
  String _extension = 'm4a';

  static Future<StreamProxy>? _starting;

  /// Audio containers AVPlayer opens as audio only under an audio name.
  static const _mp4Audio = {'mp4', 'm4a', 'm4b', 'mov'};

  static String _extensionOf(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    final dot = path.lastIndexOf('.');
    if (dot < 0 || dot == path.length - 1) return '';
    final extension = path.substring(dot + 1);
    return RegExp(r'^[a-z0-9]{1,10}$').hasMatch(extension) ? extension : '';
  }

  /// The format name to record for a resolved stream [url]: MP4 audio
  /// containers count as M4A, which AVPlayer plays (ALAC/AAC inside).
  static String? streamFormat(String url) {
    final extension = _extensionOf(url);
    if (extension.isEmpty) return null;
    return _mp4Audio.contains(extension) ? 'm4a' : extension;
  }

  /// A playable source for the resolved [url] with provider [headers]:
  /// the URL itself when nothing needs fixing, else a loopback proxy URL.
  static Future<String> playableSource(
    String url,
    Map<String, String> headers,
  ) async {
    final extension = _extensionOf(url);
    if (headers.isEmpty && !_mp4Audio.contains(extension)) return url;
    final proxy = await (_starting ??= _start());
    proxy
      .._upstream = Uri.parse(url)
      .._headers = headers
      .._extension = _mp4Audio.contains(extension)
          ? 'm4a'
          : (extension.isEmpty ? 'bin' : extension);
    return 'http://${InternetAddress.loopbackIPv4.address}:${proxy._server.port}'
        '/${proxy._token}/stream.${proxy._extension}';
  }

  static Future<StreamProxy> _start() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..autoUncompress = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = StreamProxy._(server, client);
    server.listen(proxy._handle, onError: (Object _) {});
    return proxy;
  }

  Future<void> _handle(HttpRequest request) async {
    final outgoing = request.response;
    outgoing.bufferOutput = false;
    try {
      final upstream = _upstream;
      if (upstream == null ||
          request.uri.path != '/$_token/stream.$_extension') {
        outgoing.statusCode = HttpStatus.notFound;
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        outgoing.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      final response = await _fetch(upstream, request);
      outgoing.statusCode = response.statusCode;
      for (final name in [
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.contentEncodingHeader,
      ]) {
        final value = response.headers.value(name);
        if (value != null) outgoing.headers.set(name, value);
      }
      // Name the audio, whatever the provider called the container.
      outgoing.headers.contentType = _extension == 'm4a'
          ? ContentType('audio', 'mp4')
          : (response.headers.contentType ??
                ContentType('application', 'octet-stream'));
      if (response.contentLength >= 0) {
        outgoing.contentLength = response.contentLength;
      }
      if (request.method == 'HEAD') {
        await response.drain<void>();
        return;
      }
      await for (final chunk in response) {
        outgoing.add(chunk);
        await outgoing.flush();
      }
    } catch (_) {
      try {
        outgoing.statusCode = HttpStatus.badGateway;
      } catch (_) {
        // Headers may already be on the wire mid-stream.
      }
    } finally {
      try {
        await outgoing.close();
      } catch (_) {}
    }
  }

  Future<HttpClientResponse> _fetch(Uri uri, HttpRequest incoming) async {
    for (var redirects = 0; redirects <= 5; redirects++) {
      final request = await _client
          .openUrl(incoming.method, uri)
          .timeout(const Duration(seconds: 15));
      request.followRedirects = false;
      _headers.forEach(request.headers.set);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      for (final name in [HttpHeaders.rangeHeader, HttpHeaders.ifRangeHeader]) {
        final value = incoming.headers.value(name);
        if (value != null) request.headers.set(name, value);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      if (!response.isRedirect) return response;
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.listen(null).cancel();
      if (location == null) throw const HttpException('Missing redirect');
      uri = uri.resolve(location);
    }
    throw const HttpException('Too many stream redirects');
  }
}

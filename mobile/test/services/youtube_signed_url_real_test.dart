// Opt-in: needs a real network.
//
//   VIBEGRAB_REAL_NETWORK_TEST=1 flutter test test/services/youtube_signed_url_real_test.dart
//
// Proves the exact URL the analyser hands to the download queue is
// downloadable from the device without the backend relay: status 206 and real
// media bytes. That is the route `LocalDownloadService` now uses first.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

void main() {
  final enabled = Platform.environment['VIBEGRAB_REAL_NETWORK_TEST'] == '1';

  test('signed YouTube media URL serves bytes without the relay', () async {
    final yt = YoutubeExplode();
    addTearDown(yt.close);

    final manifest =
        await yt.videos.streamsClient.getManifest('dQw4w9WgXcQ');
    expect(manifest.muxed, isNotEmpty,
        reason: 'a public video must expose at least one muxed stream');

    final stream = manifest.muxed.withHighestBitrate();
    final uri = stream.url;
    // ignore: avoid_print
    print('itag=${stream.tag} container=${stream.container.name} '
        'size=${stream.size.totalBytes} host=${uri.host}');

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(uri);
    request.headers.set('User-Agent',
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36');
    request.headers.set('Accept', '*/*');
    request.headers.set('Origin', 'https://www.youtube.com');
    request.headers.set('Referer', 'https://www.youtube.com/');
    request.headers.set('Range', 'bytes=0-65535');

    final response = await request.close();
    // ignore: avoid_print
    print('status=${response.statusCode} '
        'length=${response.contentLength} type=${response.headers.contentType}');
    expect(response.statusCode, anyOf(200, 206));

    var bytes = 0;
    await for (final chunk in response) {
      bytes += chunk.length;
      if (bytes >= 32768) break;
    }
    // ignore: avoid_print
    print('bytes=$bytes');
    expect(bytes, greaterThan(16384));
  }, skip: !enabled);
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/infrastructure/repositories/archive_original_reader.dart';

const _scope = ArchiveScope(
  profileId: 'profile',
  userId: 'user',
  deviceId: 'device',
  sourceScopeId: 'scope',
  generation: 1,
  endpoint: 'https://nas.local/api',
  endpointAliases: {'https://nas.local/api', 'https://photos.example.com/api'},
);

http.StreamedResponse _response(
  List<List<int>> chunks, {
  int status = 200,
  int? contentLength,
  Map<String, String> headers = const {},
}) => http.StreamedResponse(
  Stream.fromIterable(chunks),
  status,
  contentLength: contentLength ?? chunks.fold<int>(0, (sum, chunk) => sum + chunk.length),
  headers: headers,
);

class _TrackingClient extends http.BaseClient {
  final Future<http.StreamedResponse> Function(http.BaseRequest request) handler;
  int active = 0;
  int maxActive = 0;
  int aborted = 0;

  _TrackingClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    active++;
    maxActive = active > maxActive ? active : maxActive;
    final trigger = (request as http.Abortable).abortTrigger;
    var open = true;
    void close() {
      if (open) {
        open = false;
        active--;
      }
    }

    unawaited(
      trigger?.then((_) {
        if (open) {
          aborted++;
        }
        close();
      }),
    );
    return handler(request).then((response) {
      final body = response.stream.transform<List<int>>(
        StreamTransformer.fromHandlers(
          handleDone: (sink) {
            close();
            sink.close();
          },
        ),
      );
      return http.StreamedResponse(
        body,
        response.statusCode,
        contentLength: response.contentLength,
        headers: response.headers,
        request: request,
      );
    });
  }
}

void main() {
  final serverBytes = List<int>.generate(10000, (i) => i % 251);
  final chunks = [for (var i = 0; i < serverBytes.length; i += 1000) serverBytes.sublist(i, i + 1000)];
  final expectedSha1 = base64.encode(sha1.convert(serverBytes).bytes);

  Future<ArchiveDigest> digestWith(
    MockClientStreamHandler handler, {
    Duration? stallTimeout,
    Completer<void>? cancellation,
  }) => ArchiveOriginalReader(
    MockClient.streaming(handler),
    nonce: () => 'nonce-1',
    stallTimeout: stallTimeout,
    retryDelay: Duration.zero,
  ).digest(_scope, 'asset-1', cancellation: cancellation ?? Completer<void>());

  test('streams the original in chunks and hashes the network bytes', () async {
    final seenChunks = <int>[];
    final digest = await ArchiveOriginalReader(
      MockClient.streaming((request, body) async => _response(chunks)),
      nonce: () => 'nonce-1',
    ).digest(_scope, 'asset-1', cancellation: Completer<void>(), onProgress: (bytes, _, _) => seenChunks.add(bytes));

    expect(digest, ArchiveDigest(sha1: expectedSha1, byteCount: serverBytes.length));
    expect(seenChunks.length, chunks.length);
  });

  test('requests the unedited original with no-cache headers, a nonce and no conditional or range headers', () async {
    late http.BaseRequest seen;
    await digestWith((request, body) async {
      seen = request;
      return _response(chunks);
    });

    expect(seen.method, 'GET');
    expect(seen.url.path, '/api/assets/asset-1/original');
    expect(seen.url.queryParameters, {'edited': 'false', '_v': 'nonce-1'});
    expect(seen.url.host, 'nas.local');
    expect(seen.headers['Cache-Control'], 'no-cache, no-store');
    expect(seen.headers['Pragma'], 'no-cache');
    final lowerHeaders = seen.headers.keys.map((k) => k.toLowerCase()).toSet();
    expect(lowerHeaders.intersection({'range', 'if-none-match', 'if-modified-since'}), isEmpty);
    expect(seen.followRedirects, isFalse);
  });

  test('the digest reflects what the network returns, not what the device holds', () async {
    final otherBytes = utf8.encode('server copy is different');
    final digest = await digestWith((request, body) async => _response([otherBytes]));

    expect(digest.sha1, isNot(expectedSha1));
    expect(digest.sha1, base64.encode(sha1.convert(otherBytes).bytes));
  });

  for (final (name, status, headers) in <(String, int, Map<String, String>)>[
    ('304 not modified', 304, const {}),
    ('206 partial content', 206, const {'content-range': 'bytes 0-99/10000'}),
    ('302 redirect', 302, const {'location': 'https://other.example.com/x'}),
  ]) {
    test('rejects a $name response', () async {
      await expectLater(
        digestWith((request, body) async => _response(chunks, status: status, headers: headers)),
        throwsA(isA<ArchiveRemoteReadException>()),
      );
    });
  }

  test('rejects a 200 response that carries a content-range header', () async {
    await expectLater(
      digestWith((request, body) async => _response(chunks, headers: const {'content-range': 'bytes 0-9999/20000'})),
      throwsA(isA<ArchiveRemoteReadException>()),
    );
  });

  test('rejects a body shorter than its content-length after three attempts', () async {
    var attempts = 0;
    await expectLater(
      digestWith((request, body) async {
        attempts++;
        return _response(chunks.take(5).toList(), contentLength: serverBytes.length);
      }),
      throwsA(isA<ArchiveRemoteReadException>()),
    );
    expect(attempts, ArchiveOriginalReader.maxAttempts);
  });

  test('a stalled stream is aborted and retried at most three times', () async {
    var attempts = 0;
    await expectLater(
      digestWith((request, body) async {
        attempts++;
        return http.StreamedResponse(
          Stream<List<int>>.fromFuture(Completer<List<int>>().future),
          200,
          contentLength: serverBytes.length,
        );
      }, stallTimeout: const Duration(milliseconds: 20)),
      throwsA(isA<ArchiveRemoteReadException>()),
    );
    expect(attempts, 3);
  });

  test('a transient failure followed by a full response succeeds from the start', () async {
    var attempts = 0;
    final digest = await digestWith((request, body) async {
      if (++attempts == 1) {
        throw const SocketException('reset');
      }
      return _response(chunks);
    });

    expect(attempts, 2);
    expect(digest.sha1, expectedSha1);
  });

  test('a cancelled operation stops reading', () async {
    final cancellation = Completer<void>();
    final controller = StreamController<List<int>>();
    final future = digestWith(
      (request, body) async => http.StreamedResponse(controller.stream, 200, contentLength: serverBytes.length),
      cancellation: cancellation,
    );
    controller.add(chunks.first);
    await Future<void>.delayed(Duration.zero);
    cancellation.complete();
    controller.add(chunks[1]);

    await expectLater(future, throwsA(isA<ArchiveRemoteReadException>()));
    await controller.close();
  });

  test('refuses to read through an endpoint outside the profile aliases', () async {
    const outside = ArchiveScope(
      profileId: 'profile',
      userId: 'user',
      deviceId: 'device',
      sourceScopeId: 'scope',
      generation: 1,
      endpoint: 'https://evil.example.com/api',
      endpointAliases: {'https://nas.local/api'},
    );
    var requests = 0;
    final reader = ArchiveOriginalReader(
      MockClient.streaming((request, body) async {
        requests++;
        return _response(chunks);
      }),
    );

    await expectLater(
      reader.digest(outside, 'asset-1', cancellation: Completer<void>()),
      throwsA(isA<ArchiveRemoteReadException>()),
    );
    expect(requests, 0);
  });

  test('does not write anything to the temporary directory', () async {
    final before = Directory.systemTemp.listSync().map((e) => e.path).toSet();

    await digestWith((request, body) async => _response(chunks));

    final after = Directory.systemTemp.listSync().map((e) => e.path).toSet();
    expect(after.difference(before), isEmpty);
  });

  test('a stalled request is aborted before the next attempt starts', () async {
    final client = _TrackingClient((request) => Completer<http.StreamedResponse>().future);

    await expectLater(
      ArchiveOriginalReader(
        client,
        nonce: () => 'n',
        stallTimeout: const Duration(milliseconds: 20),
        retryDelay: Duration.zero,
      ).digest(_scope, 'asset-1', cancellation: Completer<void>()),
      throwsA(isA<ArchiveRemoteReadException>()),
    );
    await Future<void>.delayed(Duration.zero);

    expect(client.aborted, ArchiveOriginalReader.maxAttempts);
    expect(client.maxActive, 1);
    expect(client.active, 0);
  });

  test('a rejected response is aborted and its body is never read', () async {
    var bodyListened = false;
    final body = StreamController<List<int>>(onListen: () => bodyListened = true);
    final client = _TrackingClient((request) async => http.StreamedResponse(body.stream, 500));

    await expectLater(
      ArchiveOriginalReader(client).digest(_scope, 'asset-1', cancellation: Completer<void>()),
      throwsA(isA<ArchiveRemoteReadException>()),
    );
    await Future<void>.delayed(Duration.zero);

    expect(client.aborted, 1);
    expect(client.active, 0);
    expect(bodyListened, isFalse);
    unawaited(body.close());
  });

  test('a stalled body is aborted on every attempt', () async {
    final client = _TrackingClient(
      (request) async => http.StreamedResponse(StreamController<List<int>>().stream, 200, contentLength: 10),
    );

    await expectLater(
      ArchiveOriginalReader(
        client,
        stallTimeout: const Duration(milliseconds: 20),
        retryDelay: Duration.zero,
      ).digest(_scope, 'asset-1', cancellation: Completer<void>()),
      throwsA(isA<ArchiveRemoteReadException>()),
    );
    await Future<void>.delayed(Duration.zero);

    expect(client.aborted, ArchiveOriginalReader.maxAttempts);
    expect(client.maxActive, 1);
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';

typedef ArchiveReadProgress = void Function(int bytes, int? totalBytes, int attempt);

class ArchiveOriginalReader {
  static const stallTimeout = Duration(seconds: 60);
  static const maxAttempts = 3;

  final http.Client _client;
  final String Function() _nonce;
  final Duration _stallTimeout;
  final Duration _retryDelay;

  ArchiveOriginalReader(this._client, {String Function()? nonce, Duration? stallTimeout, Duration? retryDelay})
    : _nonce = nonce ?? _randomNonce,
      _stallTimeout = stallTimeout ?? ArchiveOriginalReader.stallTimeout,
      _retryDelay = retryDelay ?? const Duration(seconds: 2);

  static String _randomNonce() {
    final random = Random.secure();
    return base64Url.encode(List<int>.generate(12, (_) => random.nextInt(256))).replaceAll('=', '');
  }

  Uri originalUri(ArchiveScope scope, String assetId) {
    final base = Uri.parse(scope.endpoint);
    final uri = Uri.parse(
      '${scope.endpoint}/assets/$assetId/original',
    ).replace(queryParameters: {'edited': 'false', '_v': _nonce()});
    if (uri.host != base.host || uri.scheme != base.scheme || uri.port != base.port) {
      throw const ArchiveRemoteReadException('original url left the profile endpoint');
    }
    return uri;
  }

  Future<ArchiveDigest> digest(
    ArchiveScope scope,
    String assetId, {
    required Completer<void> cancellation,
    ArchiveReadProgress? onProgress,
  }) async {
    if (!scope.endpointAliases.contains(scope.endpoint)) {
      throw const ArchiveRemoteReadException('endpoint is not an alias of the bound profile');
    }
    ArchiveRemoteReadException? lastError;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      if (cancellation.isCompleted) {
        throw const ArchiveRemoteReadException('cancelled');
      }
      try {
        return await _digestOnce(scope, assetId, cancellation, attempt, onProgress);
      } on ArchiveRemoteReadException catch (error) {
        if (!error.retryable) {
          rethrow;
        }
        lastError = error;
        await Future<void>.delayed(_retryDelay);
      }
    }
    throw ArchiveRemoteReadException('gave up after $maxAttempts attempts: ${lastError?.reason}');
  }

  Future<ArchiveDigest> _digestOnce(
    ArchiveScope scope,
    String assetId,
    Completer<void> cancellation,
    int attempt,
    ArchiveReadProgress? onProgress,
  ) async {
    final attemptAbort = Completer<void>();
    void abort() {
      if (!attemptAbort.isCompleted) {
        attemptAbort.complete();
      }
    }

    final request =
        http.AbortableRequest(
            'GET',
            originalUri(scope, assetId),
            abortTrigger: Future.any([cancellation.future, attemptAbort.future]),
          )
          ..followRedirects = false
          ..headers.addAll(const {
            'Cache-Control': 'no-cache, no-store',
            'Pragma': 'no-cache',
            'Accept': 'application/octet-stream',
          });

    try {
      final http.StreamedResponse response;
      try {
        response = await _client.send(request).timeout(_stallTimeout);
      } on TimeoutException {
        throw const ArchiveRemoteReadException('no response before stall timeout', retryable: true);
      } on http.RequestAbortedException {
        throw const ArchiveRemoteReadException('cancelled');
      } catch (error) {
        throw ArchiveRemoteReadException('transport error: $error', retryable: true);
      }

      if (response.statusCode != 200) {
        throw ArchiveRemoteReadException('status ${response.statusCode} is not a complete 200 response');
      }
      if (response.headers.keys.any((key) => key.toLowerCase() == 'content-range')) {
        throw const ArchiveRemoteReadException('partial content-range response');
      }
      if (response.request != null && response.request!.url.host != Uri.parse(scope.endpoint).host) {
        throw const ArchiveRemoteReadException('response came from another host');
      }

      final output = _DigestSink();
      final input = sha1.startChunkedConversion(output);
      var bytes = 0;
      try {
        await for (final chunk in response.stream.timeout(_stallTimeout)) {
          if (cancellation.isCompleted) {
            throw const ArchiveRemoteReadException('cancelled');
          }
          input.add(chunk);
          bytes += chunk.length;
          onProgress?.call(bytes, response.contentLength, attempt);
        }
      } on TimeoutException {
        throw const ArchiveRemoteReadException('stalled for 60 seconds', retryable: true);
      } on http.RequestAbortedException {
        throw const ArchiveRemoteReadException('cancelled');
      } on ArchiveRemoteReadException {
        rethrow;
      } catch (error) {
        throw ArchiveRemoteReadException('stream error: $error', retryable: true);
      }
      input.close();

      final expectedLength = response.contentLength;
      if (expectedLength != null && expectedLength != bytes) {
        throw ArchiveRemoteReadException('read $bytes bytes but content-length is $expectedLength', retryable: true);
      }
      return ArchiveDigest(sha1: base64.encode(output.value!.bytes), byteCount: bytes);
    } on ArchiveRemoteReadException {
      abort();
      rethrow;
    }
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

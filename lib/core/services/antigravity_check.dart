import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/settings.dart';

class AntigravityCheckResult {
  const AntigravityCheckResult({
    required this.host,
    required this.elapsed,
    this.statusCode,
    this.regionBlocked = false,
    this.proxyAuthFailed = false,
    this.error,
  });

  final String host;
  final Duration elapsed;
  final int? statusCode;
  final bool regionBlocked;
  final bool proxyAuthFailed;
  final String? error;

  bool get reachable => statusCode != null && !proxyAuthFailed;
}

Future<AntigravityCheckResult> checkAntigravity(
  Uri uri, {
  int? proxyPort,
  AntigravityProxy? httpProxy,
  String? sourceAddress,
  Duration timeout = const Duration(seconds: 10),
}) async {
  if (httpProxy != null) {
    return _checkViaHttpProxy(
      uri,
      httpProxy,
      sourceAddress: sourceAddress,
      timeout: timeout,
    );
  }
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..findProxy = proxyPort == null
        ? (_) => 'DIRECT'
        : (_) => 'PROXY 127.0.0.1:$proxyPort';
  final watch = Stopwatch()..start();
  try {
    final request = await client.getUrl(uri).timeout(timeout);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.userAgentHeader, 'HeaNetwork');
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/json, text/plain',
    );
    final response = await request.close().timeout(timeout);
    final bytes = <int>[];
    await for (final chunk in response.timeout(timeout)) {
      bytes.addAll(chunk.take(65536 - bytes.length));
      if (bytes.length >= 65536) break;
    }
    final body = utf8.decode(bytes, allowMalformed: true).toLowerCase();
    return AntigravityCheckResult(
      host: uri.host,
      elapsed: watch.elapsed,
      statusCode: response.statusCode,
      regionBlocked:
          response.statusCode == 400 &&
          body.contains('user location is not supported'),
    );
  } on Object catch (e) {
    return AntigravityCheckResult(
      host: uri.host,
      elapsed: watch.elapsed,
      error: '$e',
    );
  } finally {
    client.close(force: true);
  }
}

bool _cannotBind(SocketException e) =>
    e.osError?.errorCode == 10049 || e.osError?.errorCode == 99;

Future<RawSocket> _connectProxySocket(
  AntigravityProxy proxy, {
  required String? sourceAddress,
  required Duration timeout,
}) async {
  final parsed = InternetAddress.tryParse(proxy.host);
  InternetAddress? target = parsed;
  if (target == null) {
    try {
      final found = await InternetAddress.lookup(proxy.host).timeout(timeout);
      target =
          found.where((a) => a.type == InternetAddressType.IPv4).firstOrNull ??
          found.firstOrNull;
    } on Object {
      target = null;
    }
  }
  final useSource =
      sourceAddress != null &&
      target != null &&
      target.type == InternetAddressType.IPv4 &&
      !target.isLoopback;

  Future<RawSocket> open(Object host, String? from) async {
    if (proxy.tls) {
      final raw = await RawSocket.connect(
        host,
        proxy.port,
        sourceAddress: from,
        timeout: timeout,
      );
      return RawSecureSocket.secure(raw, host: proxy.host).timeout(timeout);
    }
    return RawSocket.connect(
      host,
      proxy.port,
      sourceAddress: from,
      timeout: timeout,
    );
  }

  final connectHost = target ?? proxy.host;
  if (!useSource) return open(connectHost, null);
  try {
    return await open(connectHost, sourceAddress);
  } on SocketException catch (e) {
    if (!_cannotBind(e)) rethrow;
    return open(connectHost, null);
  }
}

/// Probes [uri] directly through [proxy] using explicit HTTP/HTTPS CONNECT
/// with preemptive Basic auth. Avoids `HttpClient`'s infinite 407 retry loop
/// on bad proxy credentials, binds [sourceAddress] when provided so an active
/// WinTUN adapter cannot capture and self-loop the probe, and supports
/// `https://` proxies as well.
Future<AntigravityCheckResult> _checkViaHttpProxy(
  Uri uri,
  AntigravityProxy proxy, {
  required String? sourceAddress,
  required Duration timeout,
}) async {
  final watch = Stopwatch()..start();
  final deadline = DateTime.now().add(timeout);
  Duration remaining() {
    final left = deadline.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  RawSocket? raw;
  RawSecureSocket? tunnel;
  StreamSubscription<RawSocketEvent>? sub;
  try {
    raw = await _connectProxySocket(
      proxy,
      sourceAddress: sourceAddress,
      timeout: remaining(),
    );

    final authHeader =
        proxy.username.isEmpty && proxy.password.isEmpty
            ? ''
            : 'Proxy-Authorization: Basic '
                '${base64Encode(utf8.encode('${proxy.username}:${proxy.password}'))}\r\n';
    final targetPort = uri.hasPort
        ? uri.port
        : (uri.scheme == 'https' ? 443 : 80);
    final path = uri.path.isEmpty ? '/' : uri.path;
    final pathWithQuery = uri.hasQuery ? '$path?${uri.query}' : path;

    if (uri.scheme == 'https') {
      final connectBytes = utf8.encode(
        'CONNECT ${uri.host}:$targetPort HTTP/1.1\r\n'
        'Host: ${uri.host}:$targetPort\r\n'
        '$authHeader'
        'User-Agent: HeaNetwork\r\n\r\n',
      );
      var connectOffset = raw.write(connectBytes);

      final headerEnd = Completer<String>();
      final buf = <int>[];
      sub = raw.listen(
        (event) {
          if (event == RawSocketEvent.write &&
              connectOffset < connectBytes.length) {
            final n = raw!.write(connectBytes, connectOffset);
            if (n > 0) connectOffset += n;
            if (connectOffset < connectBytes.length) raw.writeEventsEnabled = true;
          } else if (event == RawSocketEvent.read) {
            final chunk = raw!.read();
            if (chunk != null) buf.addAll(chunk);
            final end = _indexOfHeaderEnd(buf);
            if (end >= 0 && !headerEnd.isCompleted) {
              headerEnd.complete(latin1.decode(buf.sublist(0, end)));
            }
          } else if ((event == RawSocketEvent.readClosed ||
                  event == RawSocketEvent.closed) &&
              !headerEnd.isCompleted) {
            headerEnd.completeError(
              const SocketException('proxy closed connection during CONNECT'),
            );
          }
        },
        onError: (Object e) {
          if (!headerEnd.isCompleted) headerEnd.completeError(e);
        },
      );
      if (connectOffset < connectBytes.length) raw.writeEventsEnabled = true;

      final head = await headerEnd.future.timeout(remaining());
      final proxyStatus = _parseStatusCode(head);
      if (proxyStatus == HttpStatus.proxyAuthenticationRequired) {
        return AntigravityCheckResult(
          host: uri.host,
          elapsed: watch.elapsed,
          statusCode: proxyStatus,
          proxyAuthFailed: true,
        );
      }
      if (proxyStatus != HttpStatus.ok) {
        return AntigravityCheckResult(
          host: uri.host,
          elapsed: watch.elapsed,
          error:
              'Proxy CONNECT returned HTTP ${proxyStatus ?? head.split('\r\n').first}',
        );
      }

      tunnel = await RawSecureSocket.secure(
        raw,
        subscription: sub,
        host: uri.host,
      ).timeout(remaining());
      sub = null; // Owned by [tunnel] now.

      final getBytes = utf8.encode(
        'GET $pathWithQuery HTTP/1.1\r\n'
        'Host: ${uri.host}\r\n'
        'User-Agent: HeaNetwork\r\n'
        'Accept: application/json, text/plain\r\n'
        'Connection: close\r\n\r\n',
      );
      final responseBytes = await _exchangeHttp(tunnel, getBytes, remaining());
      return _resultFromBytes(uri.host, watch.elapsed, responseBytes);
    }

    final getBytes = utf8.encode(
      'GET $uri HTTP/1.1\r\n'
      'Host: ${uri.host}\r\n'
      '$authHeader'
      'User-Agent: HeaNetwork\r\n'
      'Accept: application/json, text/plain\r\n'
      'Proxy-Connection: close\r\n'
      'Connection: close\r\n\r\n',
    );
    final responseBytes = await _exchangeHttp(raw, getBytes, remaining());
    return _resultFromBytes(uri.host, watch.elapsed, responseBytes);
  } on Object catch (e) {
    return AntigravityCheckResult(
      host: uri.host,
      elapsed: watch.elapsed,
      error: '$e',
    );
  } finally {
    await sub?.cancel();
    tunnel?.close();
    raw?.close();
  }
}

Future<List<int>> _exchangeHttp(
  RawSocket socket,
  List<int> requestBytes,
  Duration timeout,
) {
  final done = Completer<List<int>>();
  final buf = <int>[];
  var writeOffset = socket.write(requestBytes);
  late StreamSubscription<RawSocketEvent> sub;

  void finish() {
    if (!done.isCompleted) {
      sub.cancel();
      done.complete(buf);
    }
  }

  sub = socket.listen(
    (event) {
      if (event == RawSocketEvent.write && writeOffset < requestBytes.length) {
        final n = socket.write(requestBytes, writeOffset);
        if (n > 0) writeOffset += n;
        if (writeOffset < requestBytes.length) socket.writeEventsEnabled = true;
      } else if (event == RawSocketEvent.read) {
        final chunk = socket.read();
        if (chunk != null) {
          final room = 65536 - buf.length;
          if (room > 0) buf.addAll(chunk.take(room));
          if (buf.length >= 65536 || _isHttpResponseComplete(buf)) {
            finish();
          }
        }
      } else if (event == RawSocketEvent.readClosed ||
          event == RawSocketEvent.closed) {
        finish();
      }
    },
    onError: (Object e) {
      if (!done.isCompleted) {
        sub.cancel();
        done.completeError(e);
      }
    },
  );
  if (writeOffset < requestBytes.length) socket.writeEventsEnabled = true;

  return done.future.timeout(
    timeout,
    onTimeout: () {
      sub.cancel();
      if (_indexOfHeaderEnd(buf) >= 0) return buf;
      throw TimeoutException('HTTP response timed out', timeout);
    },
  );
}

/// True once [buf] holds a complete HTTP response according to status code,
/// `Content-Length`, or chunked transfer terminator, so we do not wait for
/// keep-alive proxies or servers to close the TCP socket.
bool _isHttpResponseComplete(List<int> buf) {
  final end = _indexOfHeaderEnd(buf);
  if (end < 0) return false;
  final head = latin1.decode(buf.sublist(0, end));
  final status = _parseStatusCode(head);
  if (status == HttpStatus.noContent ||
      status == HttpStatus.notModified ||
      (status != null && status >= 100 && status < 200)) {
    return true;
  }
  final bodyStart = end + 4;
  final bodyLen = buf.length - bodyStart;
  for (final line in head.split('\r\n').skip(1)) {
    final sep = line.indexOf(':');
    if (sep <= 0) continue;
    final name = line.substring(0, sep).trim().toLowerCase();
    final value = line.substring(sep + 1).trim().toLowerCase();
    if (name == 'content-length') {
      final expected = int.tryParse(value);
      if (expected != null && bodyLen >= expected) return true;
    } else if (name == 'transfer-encoding' && value.contains('chunked')) {
      final bodyText = latin1.decode(buf.sublist(bodyStart));
      if (bodyText.endsWith('0\r\n\r\n') ||
          bodyText.contains('\r\n0\r\n\r\n')) {
        return true;
      }
    }
  }
  return false;
}

int _indexOfHeaderEnd(List<int> buf) {
  for (var i = 0; i <= buf.length - 4; i++) {
    if (buf[i] == 13 &&
        buf[i + 1] == 10 &&
        buf[i + 2] == 13 &&
        buf[i + 3] == 10) {
      return i;
    }
  }
  return -1;
}

int? _parseStatusCode(String headers) {
  final firstLine = headers.split('\r\n').first;
  final parts = firstLine.split(' ');
  return parts.length >= 2 ? int.tryParse(parts[1]) : null;
}

AntigravityCheckResult _resultFromBytes(
  String host,
  Duration elapsed,
  List<int> bytes,
) {
  final end = _indexOfHeaderEnd(bytes);
  if (end < 0) {
    return AntigravityCheckResult(
      host: host,
      elapsed: elapsed,
      error: 'Incomplete HTTP response',
    );
  }
  final head = latin1.decode(bytes.sublist(0, end));
  final status = _parseStatusCode(head);
  final body =
      utf8.decode(bytes.sublist(end + 4), allowMalformed: true).toLowerCase();
  return AntigravityCheckResult(
    host: host,
    elapsed: elapsed,
    statusCode: status,
    proxyAuthFailed: status == HttpStatus.proxyAuthenticationRequired,
    regionBlocked:
        status == 400 && body.contains('user location is not supported'),
  );
}

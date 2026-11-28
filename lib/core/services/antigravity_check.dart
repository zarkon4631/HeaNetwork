import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/settings.dart';

/// Countries where Google blocks Antigravity / Gemini API access.
const antigravityUnsupportedCountries = {
  'RU',
  'BY',
  'CN',
  'HK',
  'MO',
  'IR',
  'KP',
  'SY',
  'CU',
};

final _googleCountryPattern = RegExp(
  r'"(?:GL|INNERTUBE_CONTEXT_GL)":"([A-Z]{2})"',
);

class GoogleGeoResult {
  const GoogleGeoResult({
    required this.elapsed,
    this.countryCode,
    this.proxyAuthFailed = false,
    this.error,
  });

  final Duration elapsed;
  final String? countryCode;
  final bool proxyAuthFailed;
  final String? error;

  bool get unsupported =>
      countryCode != null &&
      antigravityUnsupportedCountries.contains(countryCode!.toUpperCase());
}

/// Detects which country code Google's own GeoIP assigns to the egress IP of
/// [httpProxy] or [proxyPort] by reading YouTube's `GL` marker.
Future<GoogleGeoResult> checkGoogleGeo({
  Uri? uri,
  int? proxyPort,
  AntigravityProxy? httpProxy,
  String? sourceAddress,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final target = uri ?? Uri.https('www.youtube.com', '/');
  final watch = Stopwatch()..start();
  if (httpProxy != null) {
    final res = await _fetchViaHttpProxy(
      target,
      httpProxy,
      sourceAddress: sourceAddress,
      timeout: timeout,
      maxBytes: 262144,
      userAgent: 'Mozilla/5.0',
      stopOn: (bytes) =>
          _googleCountryPattern.hasMatch(latin1.decode(bytes)),
    );
    if (res.proxyAuthFailed) {
      return GoogleGeoResult(elapsed: watch.elapsed, proxyAuthFailed: true);
    }
    if (res.error != null) {
      return GoogleGeoResult(elapsed: watch.elapsed, error: res.error);
    }
    final code = _googleCountryPattern.firstMatch(res.body)?.group(1);
    return GoogleGeoResult(elapsed: watch.elapsed, countryCode: code);
  }

  final client = HttpClient()
    ..connectionTimeout = timeout
    ..findProxy = proxyPort == null
        ? (_) => 'DIRECT'
        : (_) => 'PROXY 127.0.0.1:$proxyPort';
  try {
    final request = await client.getUrl(target).timeout(timeout);
    request.headers.set(HttpHeaders.userAgentHeader, 'Mozilla/5.0');
    final response = await request.close().timeout(timeout);
    final bytes = <int>[];
    String? code;
    await for (final chunk in response.timeout(timeout)) {
      final room = 262144 - bytes.length;
      if (room > 0) bytes.addAll(chunk.take(room));
      code = _googleCountryPattern
          .firstMatch(utf8.decode(bytes, allowMalformed: true))
          ?.group(1);
      if (code != null || bytes.length >= 262144) break;
    }
    return GoogleGeoResult(elapsed: watch.elapsed, countryCode: code);
  } on Object catch (e) {
    return GoogleGeoResult(elapsed: watch.elapsed, error: '$e');
  } finally {
    client.close(force: true);
  }
}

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
  final res = await _fetchViaHttpProxy(
    uri,
    proxy,
    sourceAddress: sourceAddress,
    timeout: timeout,
  );
  if (res.proxyAuthFailed) {
    return AntigravityCheckResult(
      host: uri.host,
      elapsed: res.elapsed,
      statusCode: HttpStatus.proxyAuthenticationRequired,
      proxyAuthFailed: true,
    );
  }
  if (res.error != null) {
    return AntigravityCheckResult(
      host: uri.host,
      elapsed: res.elapsed,
      error: res.error,
    );
  }
  return AntigravityCheckResult(
    host: uri.host,
    elapsed: res.elapsed,
    statusCode: res.statusCode,
    proxyAuthFailed: res.statusCode == HttpStatus.proxyAuthenticationRequired,
    regionBlocked:
        res.statusCode == 400 &&
        res.body.toLowerCase().contains('user location is not supported'),
  );
}

Future<
  ({
    Duration elapsed,
    int? statusCode,
    String body,
    bool proxyAuthFailed,
    String? error,
  })
>
_fetchViaHttpProxy(
  Uri uri,
  AntigravityProxy proxy, {
  required String? sourceAddress,
  required Duration timeout,
  int maxBytes = 65536,
  String userAgent = 'HeaNetwork',
  bool Function(List<int> buf)? stopOn,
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
        'User-Agent: $userAgent\r\n\r\n',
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
        return (
          elapsed: watch.elapsed,
          statusCode: proxyStatus,
          body: '',
          proxyAuthFailed: true,
          error: null,
        );
      }
      if (proxyStatus != HttpStatus.ok) {
        return (
          elapsed: watch.elapsed,
          statusCode: null,
          body: '',
          proxyAuthFailed: false,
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
        'User-Agent: $userAgent\r\n'
        'Accept: text/html, application/json, text/plain\r\n'
        'Connection: close\r\n\r\n',
      );
      final responseBytes = await _exchangeHttp(
        tunnel,
        getBytes,
        remaining(),
        maxBytes: maxBytes,
        stopOn: stopOn,
      );
      return _parseHttpBytes(watch.elapsed, responseBytes);
    }

    final getBytes = utf8.encode(
      'GET $uri HTTP/1.1\r\n'
      'Host: ${uri.host}\r\n'
      '$authHeader'
      'User-Agent: $userAgent\r\n'
      'Accept: text/html, application/json, text/plain\r\n'
      'Proxy-Connection: close\r\n'
      'Connection: close\r\n\r\n',
    );
    final responseBytes = await _exchangeHttp(
      raw,
      getBytes,
      remaining(),
      maxBytes: maxBytes,
      stopOn: stopOn,
    );
    return _parseHttpBytes(watch.elapsed, responseBytes);
  } on Object catch (e) {
    return (
      elapsed: watch.elapsed,
      statusCode: null,
      body: '',
      proxyAuthFailed: false,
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
  Duration timeout, {
  int maxBytes = 65536,
  bool Function(List<int> buf)? stopOn,
}) {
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
          final room = maxBytes - buf.length;
          if (room > 0) buf.addAll(chunk.take(room));
          if (buf.length >= maxBytes ||
              _isHttpResponseComplete(buf) ||
              (stopOn != null && stopOn(buf))) {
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

({
  Duration elapsed,
  int? statusCode,
  String body,
  bool proxyAuthFailed,
  String? error,
})
_parseHttpBytes(Duration elapsed, List<int> bytes) {
  final end = _indexOfHeaderEnd(bytes);
  if (end < 0) {
    return (
      elapsed: elapsed,
      statusCode: null,
      body: '',
      proxyAuthFailed: false,
      error: 'Incomplete HTTP response',
    );
  }
  final head = latin1.decode(bytes.sublist(0, end));
  final status = _parseStatusCode(head);
  final body = utf8.decode(bytes.sublist(end + 4), allowMalformed: true);
  return (
    elapsed: elapsed,
    statusCode: status,
    body: body,
    proxyAuthFailed: status == HttpStatus.proxyAuthenticationRequired,
    error: null,
  );
}

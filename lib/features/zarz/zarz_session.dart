import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import '../../core/storage/secure_store.dart';

/// The broker wants its one-time captcha again before it answers.
class ZarzVerificationRequired implements Exception {
  const ZarzVerificationRequired();
  @override
  String toString() => 'Verification required';
}

class ZarzException implements Exception {
  final String message;
  const ZarzException(this.message);
  @override
  String toString() => message;
}

/// A signed session with the `api.zarz.moe` broker that Mornye's Tidal and
/// Qobuz extensions stream through (protocol from
/// github.com/mornyeapp/Mornye `signed_session/`, LGPL-3.0, as ported by
/// Laya). Same protocol as the phone app's `ZarzSession.kt`.
///
/// `/bootstrap` hands back a session or a captcha URL; the captcha sends a
/// `grant` to the callback, which `/session/exchange` trades for a session
/// id and secret. Every later call is HMAC-signed with a key that rolls
/// every 5 minutes. The broker scopes a session to [appVersion], so each
/// provider holds its own.
class ZarzSession {
  ZarzSession(this.appVersion, this._store, this._dio);

  final String appVersion;
  final SecureStore _store;
  final Dio _dio;

  static const base = 'https://api.zarz.moe/v2';

  /// The callback the page uses inside Mornye; desktop swaps it for a
  /// loopback URL so the check runs in the real browser.
  static const callback = 'mornye://session-grant';

  /// The broker answers Mornye's clients; Laya sends the same.
  /// shortcut: pinned to Mornye 5.4.0, bump it if the broker starts
  /// refusing older versions.
  static const userAgent = 'Mornye/5.4.0';
  static const _scheme = 'ZARZ-HMAC-V1';
  static const _platform = 'extension';
  static const _windowSeconds = 300;

  String get _key => 'lastwave.zarz.${appVersion.split('@').first}';
  _Record? _record;

  Future<_Record> _load() async {
    final cached = _record;
    if (cached != null) return cached;
    _Record loaded;
    try {
      final raw = await _store.readSecret(_key);
      loaded = raw == null
          ? _Record.fresh()
          : _Record.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      loaded = _Record.fresh();
    }
    return _record = loaded;
  }

  Future<void> _save(_Record next) async {
    _record = next;
    await _store.writeSecret(_key, jsonEncode(next.toJson()));
  }

  /// A usable session is held; the provider is skipped until it is.
  Future<bool> isVerified() async => (await _load()).usable;

  /// Drops the session (the source was removed, or the broker refused it).
  Future<void> forget() async => _save((await _load()).cleared());

  /// The captcha page to open with its grant sent to [loopback], or '' when
  /// the broker granted a session outright.
  Future<String> verificationUrl(String loopback) async {
    final record = await _load();
    final (code, body) = await _send(
      'GET',
      '$base/bootstrap?app_version=${Uri.encodeQueryComponent(appVersion)}'
          '&install_id=${record.installId}',
      null,
      const {},
    );
    if (code < 200 || code > 299 || body == null) {
      throw ZarzException('Verification service returned HTTP $code');
    }
    if (_str(body, 'session_id').isNotEmpty &&
        _str(body, 'session_secret').isNotEmpty) {
      await _save(record.withSession(body));
      return '';
    }
    final challengeId = _str(body, 'challenge_id');
    final page = [
      _str(body, 'challenge_url'),
      _str(body, 'auth_url'),
      if (challengeId.isNotEmpty)
        '$base/challenge?id=${Uri.encodeQueryComponent(challengeId)}'
            '&cb=${Uri.encodeQueryComponent('$callback?cb_version=v2grant')}',
    ].firstWhere((u) => u.isNotEmpty,
        orElse: () => throw const ZarzException(
            'Verification service returned neither a session nor a challenge'));
    // As Mornye-Python's desktop flow: the challenge page with `cb` replaced.
    final uri = Uri.parse(page);
    return uri.replace(
        queryParameters: {...uri.queryParameters, 'cb': loopback}).toString();
  }

  /// Trades the grant from the captcha callback for a session.
  Future<void> completeGrant(String grant) async {
    final record = await _load();
    final (code, body) = await _send(
      'POST',
      '$base/session/exchange',
      jsonEncode({
        'grant': grant,
        'install_id': record.installId,
        'app_version': appVersion,
        'platform': _platform,
      }),
      const {},
    );
    if (code < 200 || code > 299 || body == null) {
      throw ZarzException('Verification was not accepted (HTTP $code)');
    }
    if (_str(body, 'session_id').isEmpty ||
        _str(body, 'session_secret').isEmpty) {
      throw const ZarzException('Verification response held no session');
    }
    await _save(record.withSession(body));
  }

  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body,
          {Map<String, String> headers = const {}}) =>
      _call('POST', path, jsonEncode(body), headers);

  /// [path] may carry a query, which (as in Mornye) is not signed.
  Future<Map<String, dynamic>> get(String path) =>
      _call('GET', path, null, const {});

  Future<Map<String, dynamic>> _call(String method, String path, String? text,
      Map<String, String> headers) async {
    await _refreshIfDue();
    var providerRetries = 0;
    while (true) {
      final current = await _load();
      if (!current.usable) {
        if (identical(_record, current)) await forget();
        throw const ZarzVerificationRequired();
      }
      final signed = signedHeaders(
        sessionId: current.id,
        sessionSecret: current.secret,
        appVersion: appVersion,
        method: method,
        path: '/v2${path.split('?').first}',
        body: text ?? '',
        nowMs: DateTime.now().millisecondsSinceEpoch,
        nonce: _randomHex(12),
      );
      final (code, body) =
          await _send(method, '$base$path', text, {...signed, ...headers});
      final error = body == null ? '' : _str(body, 'code').toUpperCase();
      if (code >= 200 && code <= 299 && body != null) return body;
      if (code == 503 &&
          error == 'PROVIDER_UNAVAILABLE' &&
          _str(body ?? const {}, 'origin').toLowerCase() == 'provider' &&
          providerRetries < 2) {
        providerRetries++;
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        continue;
      }
      if ((code == 401 && error == 'SESSION_INVALID') ||
          (code == 428 && error == 'VERIFY_REQUIRED')) {
        if (identical(_record, current)) await forget();
        throw const ZarzVerificationRequired();
      }
      final detail = body == null ? '' : _str(body, 'error');
      throw ZarzException(
          'HTTP $code for $path${detail.isEmpty ? '' : ': $detail'}');
    }
  }

  /// Mornye renews in a session's last hour, without a captcha; a failure
  /// keeps the old one.
  Future<void> _refreshIfDue() async {
    final record = await _load();
    final expiry = record.expiry;
    if (expiry == null || !record.usable) return;
    if (expiry.difference(DateTime.now().toUtc()) > const Duration(hours: 1)) {
      return;
    }
    try {
      final text = jsonEncode({'install_id': record.installId});
      final signed = signedHeaders(
        sessionId: record.id,
        sessionSecret: record.secret,
        appVersion: appVersion,
        method: 'POST',
        path: '/v2/session/refresh',
        body: text,
        nowMs: DateTime.now().millisecondsSinceEpoch,
        nonce: _randomHex(12),
      );
      final (code, body) =
          await _send('POST', '$base/session/refresh', text, signed);
      if (code >= 200 && code <= 299 && body != null) {
        await _save(record.withSession(body, keepMissing: true));
      }
    } catch (_) {}
  }

  Future<(int, Map<String, dynamic>?)> _send(String method, String url,
      String? body, Map<String, String> headers) async {
    final res = await _dio.request<String>(
      url,
      data: body,
      options: Options(
        method: method,
        headers: {
          'Accept': 'application/json',
          'User-Agent': userAgent,
          if (body != null) 'Content-Type': 'application/json',
          ...headers,
        },
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
        sendTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30),
      ),
    );
    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(res.data ?? '');
      if (decoded is Map<String, dynamic>) json = decoded;
    } catch (_) {}
    return (res.statusCode ?? 0, json);
  }

  static String _str(Map<String, dynamic> m, String k) {
    final v = m[k];
    return v == null ? '' : v.toString();
  }

  /// The `grant` on a captcha callback query, or null.
  static String? grantFrom(Uri uri) {
    final g = uri.queryParameters['grant'];
    return (g == null || g.isEmpty) ? null : g;
  }

  static String sha256Hex(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  /// Mornye's `protocol::signed_headers`; pure so it is checked against
  /// fixed inputs (same vectors as the phone app and Laya).
  static Map<String, String> signedHeaders({
    required String sessionId,
    required String sessionSecret,
    required String appVersion,
    required String method,
    required String path,
    required String body,
    required int nowMs,
    required String nonce,
  }) {
    final timestamp =
        DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true)
            .toIso8601String();
    final hash = sha256Hex(body);
    final window = (nowMs ~/ 1000) ~/ _windowSeconds;
    final rolling = _hmac(sessionSecret, '$window:$sessionId');
    final signing = [
      _scheme, method, path, '', hash, timestamp, nonce, sessionId,
      appVersion, _platform,
    ].join('\n');
    return {
      'X-Zarz-Session': sessionId,
      'X-Zarz-Timestamp': timestamp,
      'X-Zarz-Nonce': nonce,
      'X-Zarz-Body-SHA256': hash,
      'X-Zarz-Signature': _hmac(rolling, signing),
      'X-Zarz-App-Version': appVersion,
      'X-Zarz-Platform': _platform,
    };
  }

  static String _hmac(String key, String message) => base64Url
      .encode(Hmac(sha256, utf8.encode(key)).convert(utf8.encode(message)).bytes)
      .replaceAll('=', '');

  static final _random = Random.secure();
  static String _randomHex(int bytes) => List.generate(
          bytes, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'))
      .join();
}

class _Record {
  final String installId;
  final String id;
  final String secret;
  final String expiresAt;

  const _Record(this.installId, this.id, this.secret, this.expiresAt);

  factory _Record.fresh() => _Record(ZarzSession._randomHex(16), '', '', '');

  factory _Record.fromJson(Map<String, dynamic> j) => _Record(
        (j['install_id'] ?? '').toString().isEmpty
            ? ZarzSession._randomHex(16)
            : j['install_id'].toString(),
        (j['session_id'] ?? '').toString(),
        (j['session_secret'] ?? '').toString(),
        (j['expires_at'] ?? '').toString(),
      );

  Map<String, String> toJson() => {
        'install_id': installId,
        'session_id': id,
        'session_secret': secret,
        'expires_at': expiresAt,
      };

  DateTime? get expiry =>
      expiresAt.isEmpty ? null : DateTime.tryParse(expiresAt)?.toUtc();

  bool get usable =>
      id.isNotEmpty &&
      secret.isNotEmpty &&
      (expiry == null || DateTime.now().toUtc().isBefore(expiry!));

  _Record cleared() => _Record(installId, '', '', '');

  _Record withSession(Map<String, dynamic> b, {bool keepMissing = false}) {
    String pick(String k, String old) {
      final v = (b[k] ?? '').toString();
      return v.isEmpty && keepMissing ? old : v;
    }

    return _Record(installId, pick('session_id', id),
        pick('session_secret', secret), pick('expires_at', expiresAt));
  }
}

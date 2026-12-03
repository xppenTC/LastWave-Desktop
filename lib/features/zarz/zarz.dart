import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/network/dio_factory.dart';
import '../../core/storage/secure_store.dart';
import '../addons/addon_api.dart';
import 'zarz_session.dart';

/// Tidal and Qobuz as built-in lossless sources: catalogue search against
/// each service's public web API, streams through the broker Mornye's
/// extensions use ([ZarzSession]). Ported from Mornye's `tidal-web` /
/// `qobuz-web` extensions as Laya does it (LGPL-3.0); same as the phone
/// app's `Zarz.kt`.
///
/// They live in the addon list as `zarz://tidal` / `zarz://qobuz`, so
/// [AddonApi] asks them in the list's order like any addon.
class Zarz {
  Zarz(SecureStore store, [Dio? dio]) {
    final client = dio ?? DioFactory.create();
    providers = [
      ZarzProvider._tidal(store, client),
      ZarzProvider._qobuz(store, client),
    ];
  }

  static const scheme = 'zarz://';
  late final List<ZarzProvider> providers;

  static bool isZarz(String url) =>
      url.trim().toLowerCase().startsWith(scheme);

  ZarzProvider? provider(String url) {
    final u = url.trim().toLowerCase();
    for (final p in providers) {
      if (p.url == u) return p;
    }
    return null;
  }

  /// Runs the captcha in the default browser and waits for its grant on a
  /// loopback port (the page accepts a real browser where an embedded old
  /// WebKit may not). True once a session is held.
  static Future<bool> verify(ZarzProvider provider,
      {Duration timeout = const Duration(minutes: 5)}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final page = await provider.session.verificationUrl(
          'http://127.0.0.1:${server.port}/session-grant');
      if (page.isEmpty) return true;
      if (!await launchUrl(Uri.parse(page),
          mode: LaunchMode.externalApplication)) {
        throw const ZarzException('Could not open the browser');
      }
      await for (final request in server.timeout(timeout)) {
        final grant = request.uri.path == '/session-grant'
            ? ZarzSession.grantFrom(request.uri)
            : null;
        request.response
          ..statusCode = grant == null ? 404 : 200
          ..headers.contentType = ContentType.html
          ..write(grant == null
              ? ''
              : '<p>${provider.label} verified. You can close this tab.</p>');
        await request.response.close();
        if (grant != null) {
          await provider.session.completeGrant(grant);
          return true;
        }
      }
      return false;
    } on TimeoutException {
      return false;
    } finally {
      await server.close(force: true);
    }
  }
}

final zarzProvider =
    Provider<Zarz>((ref) => Zarz(ref.watch(secureStoreProvider)));

/// One built-in source. Track ids it returns are tagged `zarz://<id>#<raw>`
/// so [AddonApi] only asks this source to stream them.
class ZarzProvider {
  ZarzProvider._(this.id, this.label, String appVersion, SecureStore store,
      this._dio)
      : session = ZarzSession(appVersion, store, _dio);

  factory ZarzProvider._tidal(SecureStore s, Dio d) =>
      ZarzProvider._('tidal', 'Tidal', 'tidal-web@1.2.5', s, d);
  factory ZarzProvider._qobuz(SecureStore s, Dio d) =>
      ZarzProvider._('qobuz', 'Qobuz', 'qobuz-web@1.2.21', s, d);

  final String id;
  final String label;
  final ZarzSession session;
  final Dio _dio;

  String get url => '${Zarz.scheme}$id';
  bool owns(String trackId) => trackId.startsWith('$url#');
  String _raw(String trackId) => trackId.substring(url.length + 1);

  static const _limit = 20;
  // Tidal's own public web-player client, as Mornye's tidal-web uses it.
  static const _tidalClientId = 'txNoH4kkV41MfH25';
  static const _tidalClientKey =
      'dQjy0MinCEvxi1O4UmxvxWnDjt4cgHBPw8ll6nYBk98=';
  static const _qobuzAppId = '798273057';
  static const _qobuzWidgetAppId = '735532640';

  String _tidalToken = '';
  DateTime _tidalTokenExpires = DateTime.fromMillisecondsSinceEpoch(0);

  Future<Map<String, dynamic>?> _getJson(String url,
      {Map<String, String> headers = const {}, Object? form}) async {
    final res = await _dio.request<String>(
      url,
      data: form,
      options: Options(
        method: form == null ? 'GET' : 'POST',
        headers: {
          'Accept': 'application/json',
          'User-Agent': ZarzSession.userAgent,
          ...headers,
        },
        contentType: form == null ? null : Headers.formUrlEncodedContentType,
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
      ),
    );
    if ((res.statusCode ?? 0) == 401 && id == 'tidal') _tidalToken = '';
    if ((res.statusCode ?? 0) < 200 || (res.statusCode ?? 0) > 299) {
      return null;
    }
    try {
      final d = jsonDecode(res.data ?? '');
      return d is Map<String, dynamic> ? d : null;
    } catch (_) {
      return null;
    }
  }

  /// Tidal's signed-out web session: its search answers nothing else since
  /// 2026-11-20.
  Future<String> _tidalAccessToken() async {
    if (_tidalToken.isNotEmpty &&
        DateTime.now().isBefore(_tidalTokenExpires)) {
      return _tidalToken;
    }
    final body = await _getJson('https://auth.tidal.com/v1/oauth2/token',
        form: {
          'client_id': _tidalClientId,
          'client_secret': _tidalClientKey,
          'grant_type': 'client_credentials',
        });
    final token = body?['access_token']?.toString() ?? '';
    if (token.isEmpty) throw const ZarzException('Tidal gave no access token');
    final life = (body?['expires_in'] as num?)?.toInt() ?? 3600;
    _tidalToken = token;
    _tidalTokenExpires =
        DateTime.now().add(Duration(seconds: (life - 60).clamp(60, life)));
    return token;
  }

  Future<List<AddonTrack>> search(String query) async {
    if (!await session.isVerified()) return const [];
    final q = Uri.encodeQueryComponent(query);
    if (id == 'tidal') {
      final body = await _getJson(
          'https://tidal.com/v1/search/tracks?query=$q&limit=$_limit&offset=0'
          '&countryCode=US&locale=en_US&deviceType=BROWSER',
          headers: {'Authorization': 'Bearer ${await _tidalAccessToken()}'});
      final items = body?['items'];
      if (items is! List) throw const ZarzException('Tidal search failed');
      return [
        for (final t in items.whereType<Map<String, dynamic>>())
          if (t['streamReady'] != false && '${t['id'] ?? ''}'.isNotEmpty)
            AddonTrack(
              id: '$url#${t['id']}',
              title: _withVersion(t),
              artist: (t['artists'] is List)
                  ? (t['artists'] as List)
                      .whereType<Map>()
                      .map((a) => '${a['name'] ?? ''}')
                      .join(', ')
                  : '${(t['artist'] as Map?)?['name'] ?? ''}',
              album: '${(t['album'] as Map?)?['title'] ?? ''}',
              durationSeconds: (t['duration'] as num?)?.toInt() ?? 0,
              audioQuality: ((t['mediaMetadata'] as Map?)?['tags'] is List &&
                      ((t['mediaMetadata'] as Map)['tags'] as List)
                          .contains('HIRES_LOSSLESS'))
                  ? 'HI_RES_LOSSLESS'
                  : '${t['audioQuality'] ?? ''}',
            ),
      ];
    }
    // The broker's signed Qobuz catalogue first, as qobuz-web does;
    // Qobuz's own public API only when that fails.
    final params = 'query=$q&limit=$_limit&offset=0';
    Map<String, dynamic>? body;
    try {
      body = await session.get('/qbz/track/search?$params&app_id=$_qobuzAppId');
    } on ZarzVerificationRequired {
      rethrow;
    } catch (_) {
      body = await _getJson(
          'https://www.qobuz.com/api.json/0.2/track/search?$params',
          headers: {'X-App-Id': _qobuzWidgetAppId});
    }
    final items = (body?['tracks'] as Map?)?['items'];
    if (items is! List) {
      throw const ZarzException('Qobuz search returned no track list');
    }
    return [
      for (final t in items.whereType<Map<String, dynamic>>())
        if (t['streamable'] != false && '${t['id'] ?? ''}'.isNotEmpty)
          AddonTrack(
            id: '$url#${t['id']}',
            title: _withVersion(t),
            artist: '${(t['performer'] as Map?)?['name'] ?? ''}'.isNotEmpty
                ? '${(t['performer'] as Map)['name']}'
                : '${((t['album'] as Map?)?['artist'] as Map?)?['name'] ?? ''}',
            album: '${(t['album'] as Map?)?['title'] ?? ''}',
            durationSeconds: (t['duration'] as num?)?.toInt() ?? 0,
            audioQuality: ((t['maximum_bit_depth'] as num?) ?? 0) > 16
                ? 'HI_RES_LOSSLESS'
                : 'LOSSLESS',
          ),
    ];
  }

  static String _withVersion(Map<String, dynamic> t) {
    final v = '${t['version'] ?? ''}'.trim();
    return '${t['title'] ?? ''}${v.isEmpty ? '' : ' ($v)'}';
  }

  /// One-use ticket the broker wants before a stream call.
  Future<String> _ticket(String provider, String resource) async {
    final p = await session.post('/tickets', {
      'capability': 'download_ticket',
      'provider': provider,
      'resource_hash':
          ZarzSession.sha256Hex('$provider:track:${resource.toLowerCase()}'),
    });
    final t = '${p['ticket_id'] ?? p['ticket'] ?? ''}';
    if (t.isEmpty) throw const ZarzException('Ticket response held no ticket');
    return t;
  }

  /// The stream answer in the addon protocol's shape (`url` or
  /// `manifestXml`, `bitDepth`, `sampleRate`) for [AddonApi]'s builder.
  /// Lossless tiers only: `high` and Atmos are not offered through here.
  Future<Map<String, dynamic>?> stream(
      String trackId, String serverQuality) async {
    final raw = _raw(trackId);
    if (id == 'tidal') {
      final tier = switch (serverQuality) {
        'hi_res' => 'HI_RES_LOSSLESS',
        'lossless' => 'LOSSLESS',
        _ => null,
      };
      if (tier == null) return null;
      final ticket = await _ticket('tid', raw);
      final payload = await session.post('/dl/tid', {'id': raw, 'quality': tier},
          headers: {'X-Zarz-Ticket': ticket});
      final data = payload['data'];
      if (data is! Map<String, dynamic>) return null;
      if ('${data['assetPresentation'] ?? ''}'.toUpperCase() == 'PREVIEW') {
        return null;
      }
      final encoded = '${data['manifest'] ?? ''}';
      if (encoded.isEmpty) return null;
      final manifest = utf8.decode(base64Decode(encoded));
      final common = {
        'codec': 'flac',
        'bitDepth': data['bitDepth'],
        'sampleRate': data['sampleRate'],
      };
      if (manifest.trimLeft().startsWith('{')) {
        final urls = (jsonDecode(manifest) as Map)['urls'];
        if (urls is! List || urls.isEmpty) return null;
        return {...common, 'url': '${urls.first}'};
      }
      return {...common, 'manifestXml': manifest};
    }
    final tier = switch (serverQuality) {
      'hi_res' => 'hi-res-max',
      'lossless' => 'cd',
      _ => null,
    };
    if (tier == null) return null;
    final trackUrl = 'https://open.qobuz.com/track/$raw';
    // The broker hashes the ticket on `url`, not the id.
    final ticket = await _ticket('qbz', trackUrl);
    final payload = await session.post(
        '/dl/qbz',
        {
          'quality': tier,
          'upload_to_r2': false,
          'id': raw,
          'type': 'track',
          'url': trackUrl,
        },
        headers: {'X-Zarz-Ticket': ticket});
    final nested = payload['data'] is Map ? payload['data'] as Map : const {};
    String pick(Map m) => ['download_url', 'url', 'link']
        .map((k) => '${m[k] ?? ''}')
        .firstWhere((v) => v.isNotEmpty, orElse: () => '');
    final link = pick(payload).isNotEmpty ? pick(payload) : pick(nested);
    if (link.isEmpty) return null;
    return {
      'url': link,
      'codec': 'flac',
      'bitDepth': payload['bit_depth'] ?? nested['bit_depth'],
      // Qobuz states kHz (44.1); the builder reads either.
      'sampleRate': payload['sampling_rate'] ?? nested['sampling_rate'],
    };
  }
}

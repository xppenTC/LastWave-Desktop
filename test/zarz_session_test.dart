import 'package:flutter_test/flutter_test.dart';
import 'package:lastwave_desktop/features/zarz/zarz_session.dart';

void main() {
  // Same fixed inputs and expected values as the phone app's and Laya's
  // tests of Mornye's `protocol::signed_headers`.
  test('signs like Mornye', () {
    final h = ZarzSession.signedHeaders(
      sessionId: 'sess_abc',
      sessionSecret: 's3cret',
      appVersion: 'tidal-web@1.2.5',
      method: 'POST',
      path: '/v2/dl/tid',
      body: '{"id":"1"}',
      nowMs: 1763600000123,
      nonce: '0123456789abcdef01234567',
    );
    expect(h['X-Zarz-Timestamp'], '2025-11-20T00:53:20.123Z');
    expect(h['X-Zarz-Body-SHA256'],
        '5811967f540d300d249ab30ae681359a7815fdb5d3dc71a94be1d491006a6b27');
    expect(h['X-Zarz-Signature'], '-Sc29Qr3jhQm3NKVc0iNBUBdh8cTtk6NkgQw9GLRd6I');
    expect(h['X-Zarz-Platform'], 'extension');
  });

  test('a whole second still carries .000', () {
    final h = ZarzSession.signedHeaders(
      sessionId: 's',
      sessionSecret: 'k',
      appVersion: 'v',
      method: 'GET',
      path: '/v2/x',
      body: '',
      nowMs: 1763600000000,
      nonce: 'n',
    );
    expect(h['X-Zarz-Timestamp'], '2025-11-20T00:53:20.000Z');
  });

  test('reads the grant from the loopback callback', () {
    expect(
        ZarzSession.grantFrom(Uri.parse(
            'http://127.0.0.1:5000/session-grant?cb_version=v2grant&grant=gr_4%2F56')),
        'gr_4/56');
    expect(ZarzSession.grantFrom(Uri.parse('http://127.0.0.1:5000/session-grant')),
        isNull);
  });
}

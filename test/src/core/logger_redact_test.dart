import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qiscus_chat_sdk/src/core.dart';

const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefSIGNATURE';

void main() {
  group('Logger.redact', () {
    test('url token, json token, header and bare key', () {
      expect(Logger.redact('wss://x/socket/websocket?token=$jwt&vsn=2.0.0'),
          'wss://x/socket/websocket?token=***&vsn=2.0.0');
      expect(Logger.redact('{"token": "$jwt", "a": 1}'),
          '{"token": "***", "a": 1}');
      expect(Logger.redact('{"identity_token":"$jwt"}'),
          '{"identity_token":"***"}');
      expect(Logger.redact("-H 'qiscus-sdk-token: $jwt' -H 'x: y'"),
          "-H 'qiscus-sdk-token: ***' -H 'x: y'");
      expect(Logger.redact('{password: hunter2, name: bob}'),
          '{password: ***, name: bob}');
    });

    test('Bearer values are redacted whole', () {
      expect(Logger.redact('authorization: Bearer $jwt'), 'authorization: ***');
      expect(Logger.redact('sent Bearer $jwt to x'), 'sent Bearer *** to x');
    });

    test('long text without separators stays linear', () {
      final inputs = [
        'a' * 50000,
        'realtime_' * 6000,
        'token' * 10000,
        'token ' * 8000,
        ' ' * 50000,
        'a-' * 25000,
      ];
      for (final text in inputs) {
        final watch = Stopwatch()..start();
        Logger.redact(text);
        expect(watch.elapsedMilliseconds, lessThan(1000),
            reason: 'input starts with ${text.substring(0, 10)}');
      }
    });

    test('keeps ordinary text', () {
      const text = 'QRealtime(phoenix) -> socket token failed (status 403)';
      expect(Logger.redact(text), text);
    });

    test('redactValue is per key and recursive, without mutating', () {
      final input = {
        'results': {'token': jwt, 'name': 'a'},
        'list': [
          {'realtime_token': jwt}
        ],
      };
      final out = Logger.redactValue(input).toString();
      expect(out, isNot(contains('eyJ')));
      expect(out, contains('name: a'));
      expect((input['results']! as Map)['token'], jwt);
    });
  });

  test('dio2curl redacts token headers, query and body', () {
    final curl = dio2curl(RequestOptions(
      path: 'http://example.invalid/x',
      method: 'POST',
      headers: {'qiscus-sdk-token': jwt, 'qiscus-sdk-app-id': 'app'},
      queryParameters: {'token': jwt, 'room_id': 1},
      data: {'identity_token': jwt, 'name': 'n'},
    ));
    expect(curl, isNot(contains('eyJ')));
    expect(curl, contains("qiscus-sdk-token: ***"));
    expect(curl, contains('qiscus-sdk-app-id: app'));
    expect(curl, contains('room_id=1'));
  });

  test('RedactedDioLogger prints long tokens whole-message redacted', () {
    final out = <String>[];
    final logger = RedactedDioLogger(out.add);
    final options = RequestOptions(
      path: 'http://example.invalid/realtime_token',
      headers: {'qiscus-sdk-token': jwt},
      data: {'token': jwt * 5},
    );
    logger.onRequest(options, RequestInterceptorHandler());
    logger.onResponse(
        Response(requestOptions: options, statusCode: 200, data: {
          'results': {'token': jwt * 5, 'url': 'wss://gw'}
        }),
        ResponseInterceptorHandler());
    final all = out.join('\n');
    expect(all, isNot(contains('eyJ')));
    expect(all, contains('wss://gw'));
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qiscus_chat_sdk/src/core.dart';

class _Req extends IApiRequest<Json> {
  const _Req();
  @override
  String get url => 'http://example.invalid/api/v2/mobile/auth/nonce';
  @override
  IRequestMethod get method => IRequestMethod.post;
  @override
  Json format(Json json) => json;
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions) handler;
  @override
  Future<ResponseBody> fetch(
          RequestOptions o, Stream<Uint8List>? s, Future<void>? c) =>
      handler(o);
  @override
  void close({bool force = false}) {}
}

Dio _dio(Future<ResponseBody> Function(RequestOptions) handler) =>
    Dio()..httpClientAdapter = _Adapter(handler);

ResponseBody _json(int status, Object body) => ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

Future<QError> _failure(Dio dio) async {
  try {
    await dio.sendApiRequest(const _Req());
  } on QError catch (e) {
    return e;
  }
  fail('expected QError');
}

void main() {
  _contextTests();
  test('no response: readable message, never "null"', () async {
    final dio = _dio((o) async => throw DioException.connectionError(
          requestOptions: o,
          reason: 'Failed host lookup',
          error: const SocketException('Failed host lookup: api3.qiscus.com'),
        ));
    final e = await _failure(dio);
    expect(e.message, isNot(contains('null')));
    expect(e.message, startsWith('connection error'));
    expect(e.message, contains('Failed host lookup'));
    expect(e.statusCode, isNull);
  });

  test('no response, no detail: falls back to type label', () async {
    final dio = _dio((o) async => throw DioException.connectionTimeout(
        timeout: const Duration(seconds: 1), requestOptions: o));
    final e = await _failure(dio);
    expect(e.message, isNot('null'));
    expect(e.message, startsWith('connection timeout'));
  });

  test('4xx uses error.detailed_messages[0] and status code', () async {
    final dio = _dio((o) async => _json(400, {
          'error': {
            'message': 'Bad Request',
            'detailed_messages': ['app_id is required', 'other'],
          }
        }));
    final e = await _failure(dio);
    expect(e.message, 'app_id is required');
    expect(e.statusCode, 400);
  });

  test('4xx falls back to error.message', () async {
    final dio = _dio((o) async => _json(401, {
          'error': {'message': 'Unauthorized'}
        }));
    final e = await _failure(dio);
    expect(e.message, 'Unauthorized');
    expect(e.statusCode, 401);
  });

  test('5xx with non-JSON body falls back to status and body', () async {
    final dio = _dio((o) async => ResponseBody.fromString('boom', 502));
    final e = await _failure(dio);
    expect(e.message, 'HTTP 502: boom');
    expect(e.statusCode, 502);
  });

  test('QError.from passes QError through unchanged', () {
    final original = QError('x');
    expect(identical(QError.from(original), original), isTrue);
    expect(QError.from(StateError('s')).message, contains('s'));
  });

  test('QError thrown inside tryCatch is not re-wrapped', () async {
    final original = QError('inner');
    Object? caught;
    try {
      await tryCatch<int>(() async => throw original).run();
    } catch (e) {
      caught = e;
    }
    expect(identical(caught, original), isTrue);
    expect((caught as QError).message, 'inner');
  });

  test('tryCatch on offline Dio request throws a readable QError', () async {
    final dio = _dio((o) async => throw DioException.connectionError(
        requestOptions: o, reason: 'offline'));
    Object? caught;
    try {
      await tryCatch(() => dio.sendApiRequest(const _Req())).run();
    } catch (e) {
      caught = e;
    }
    expect(caught, isA<QError>());
    final m = (caught as QError).message;
    expect(m, contains('offline'));
    expect(m, isNot(contains('QError')));
  });
}

void _contextTests() {
  group('QError.context', () {
    test('keeps prefix, original message and statusCode, no nested QError(',
        () {
      final inner = QError('boom', null, 503);
      final e = QError.context('Sync failed', inner);
      expect(e.message, 'Sync failed: boom');
      expect(e.statusCode, 503);
      expect(e.message, isNot(contains('QError(')));
      expect(e.toString(),
          isNot(contains('QError(message: Sync failed: QError(')));
    });

    test('plain error is stringified after the prefix', () {
      final e = QError.context('Ctx', StateError('bad'));
      expect(e.message, 'Ctx: Bad state: bad');
      expect(e.statusCode, isNull);
    });

    test('DioException keeps status code', () {
      final req = RequestOptions(path: '/x');
      final dio = DioException(
        requestOptions: req,
        type: DioExceptionType.badResponse,
        response: Response(requestOptions: req, statusCode: 500, data: {
          'error': {'message': 'server down'}
        }),
      );
      final e = QError.context('Ctx', dio);
      expect(e.message, 'Ctx: server down');
      expect(e.statusCode, 500);
    });

    test('QError.from returns the same QError', () {
      final inner = QError('x');
      expect(identical(QError.from(inner), inner), isTrue);
    });
  });
}

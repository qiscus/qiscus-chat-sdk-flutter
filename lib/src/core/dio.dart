part of qiscus_chat_sdk.core;

Reader<Tuple2<Storage, Logger>, Dio> getDio =
    Reader((Tuple2<Storage, Logger> r) {
  var storage = r.first;
  var logger = r.second;

  final interceptor = InterceptorsWrapper(
    onRequest: (request, handler) {
      request.baseUrl = '${storage.baseUrl}/api/v2/mobile/';
      request.headers['qiscus-sdk-app-id'] = storage.appId;
      request.headers['qiscus-sdk-version'] = '$sdkPlatformName-$sdkVersion';
      request.headers['qiscus-sdk-device-brand'] = Platform.operatingSystem;
      request.headers['qiscus-sdk-device-os-version'] =
          Platform.operatingSystemVersion;

      if (request.queryParameters.isNotEmpty) {
        var qp = <String>[];
        for (var entry in request.queryParameters.entries) {
          if (entry.value is List) {
            for (var item in entry.value) {
              qp.add('${entry.key}[]=$item');
            }
          } else {
            qp.add('${entry.key}=${entry.value}');
          }
        }
        request.path += '?';
        request.path += qp.join('&');
        request.queryParameters = <String, Object?>{};
      }

      if (storage.token != null) {
        request.headers['qiscus-sdk-token'] = storage.token;
        request.headers['qiscus-sdk-user-id'] = storage.userId;
      }
      if (storage.customHeaders.isNotEmpty == true) {
        request.headers.addAll(storage.customHeaders);
      }
      handler.next(request);
    },
  );
  var curl = InterceptorsWrapper(
    onRequest: (request, handler) {
      logger.log('QiscusSDK ->: ${dio2curl(request)}');
      return handler.next(request);
    },
  );
  var dio = Dio(BaseOptions())
    ..interceptors.addAll([
      interceptor,
      curl,
    ]);

  if (logger.enabled && logger.level == QLogLevel.verbose) {
    dio.interceptors.add(RedactedDioLogger((o) => logger.log(o)));
  }
  return dio;
});

/// Log verbose request/response. Pengganti `PrettyDioLogger`: nilai key
/// sensitif (`qiscus-sdk-token`, `token`, `identity_token`, `password`, ...)
/// diganti `***` per key sebelum dicetak, dan setiap pesan dicetak utuh
/// (PrettyDioLogger memecah string panjang sehingga JWT lolos dari redaksi
/// berbasis baris).
class RedactedDioLogger extends Interceptor {
  RedactedDioLogger(this._print);

  final void Function(String) _print;

  static String _body(Object? data) {
    try {
      return jsonEncode(Logger.redactValue(data));
    } catch (_) {
      return Logger.redact('$data');
    }
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    _print('--> ${options.method} ${options.uri}\n'
        'headers: ${_body(options.headers)}\n'
        'body: ${_body(options.data)}');
    handler.next(options);
  }

  @override
  void onResponse(
      Response<dynamic> response, ResponseInterceptorHandler handler) {
    _print('<-- ${response.statusCode} ${response.requestOptions.uri}\n'
        'body: ${_body(response.data)}');
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _print('<-- error ${err.type.name} ${err.requestOptions.uri}\n'
        'status: ${err.response?.statusCode}\n'
        'body: ${_body(err.response?.data)}');
    handler.next(err);
  }
}

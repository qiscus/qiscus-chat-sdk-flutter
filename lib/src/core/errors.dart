part of qiscus_chat_sdk.core;

class QError with EquatableMixin implements Error {
  final String message;
  final StackTrace? stackTrace;

  /// HTTP status code of the failed response, or null when the error did not
  /// come from an HTTP response (no connection, timeout, etc).
  final int? statusCode;

  QError(this.message, [this.stackTrace, this.statusCode]);

  /// Converts any error into a [QError]. An existing [QError] is returned
  /// unchanged so errors are never wrapped twice.
  factory QError.from(Object error, [StackTrace? stackTrace]) {
    if (error is QError) return error;
    if (error is DioException) return QError._fromDio(error, stackTrace);
    return QError(error.toString(), stackTrace);
  }

  /// Seperti [QError.from] tetapi dengan awalan [context] pada pesan, tanpa
  /// pernah menempelkan `QError(...)` ke dalam teks. Pesan asli, status HTTP
  /// dan stack trace dari error yang ditangkap tetap dipertahankan.
  factory QError.context(
    String context,
    Object error, [
    StackTrace? stackTrace,
  ]) {
    final inner = error is QError || error is DioException
        ? QError.from(error, stackTrace)
        : null;
    if (inner != null) {
      return QError(
        '$context: ${inner.message}',
        stackTrace ?? inner.stackTrace,
        inner.statusCode,
      );
    }
    return QError('$context: $error', stackTrace);
  }

  factory QError._fromDio(DioException err, StackTrace? stackTrace) {
    final res = err.response;
    final status = res?.statusCode;
    if (res == null) {
      final detail = err.message ?? err.error?.toString();
      final label = _dioTypeLabel(err.type);
      final message =
          (detail == null || detail.isEmpty) ? label : '$label: $detail';
      return QError(message, stackTrace ?? err.stackTrace);
    }

    String? message;
    final data = res.data;
    dynamic json = data;
    if (data is String) {
      try {
        json = jsonDecode(data);
      } catch (_) {
        json = null;
      }
    }
    if (json is Map) {
      final error = json['error'];
      if (error is Map) {
        final detailed = error['detailed_messages'];
        if (detailed is List && detailed.isNotEmpty) {
          message = detailed.first?.toString();
        }
        message ??= error['message']?.toString();
      } else if (error is String) {
        message = error;
      }
      message ??= json['message']?.toString();
    }
    message ??= (data == null || data.toString().isEmpty)
        ? 'HTTP $status${res.statusMessage != null ? ' ${res.statusMessage}' : ''}'
        : 'HTTP $status: $data';
    return QError(message, stackTrace ?? err.stackTrace, status);
  }

  static String _dioTypeLabel(DioExceptionType type) {
    switch (type) {
      case DioExceptionType.connectionTimeout:
        return 'connection timeout';
      case DioExceptionType.sendTimeout:
        return 'send timeout';
      case DioExceptionType.receiveTimeout:
        return 'receive timeout';
      case DioExceptionType.badCertificate:
        return 'bad certificate';
      case DioExceptionType.connectionError:
        return 'connection error';
      case DioExceptionType.cancel:
        return 'request cancelled';
      case DioExceptionType.badResponse:
        return 'bad response';
      case DioExceptionType.unknown:
      default:
        return 'unknown network error';
    }
  }

  @override
  List<Object> get props => [message];
  @override
  bool get stringify => true;
}

class QRawError {
  /// An readable human error message
  final String message;

  /// Raw error message from error object
  final String rawMessage;

  const QRawError(this.message, this.rawMessage);
}

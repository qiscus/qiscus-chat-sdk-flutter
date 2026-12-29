part of qiscus_chat_sdk.core;

enum QLogLevel {
  verbose,
  log,
  debug,
}

class Logger {
  const Logger(this.storage);

  final Storage storage;

  QLogLevel get level => storage.logLevel;
  bool get enabled => storage.debugEnabled;

  /// Token tidak boleh masuk log (SPEC S1): `token=...` di URL dan
  /// `"token":"..."` di body.
  static const _keys = r'(?:token|authorization|password|secret|api[_-]?key)';
  static final _quoted = RegExp(
      '(["\x27]?$_keys["\x27]?\\s*[:=]\\s*["\x27])[^"\x27]*',
      caseSensitive: false);
  static final _bare = RegExp(
      '(["\x27]?$_keys["\x27]?\\s*[:=]\\s*)(?!["\x27])(?:(?:bearer|basic)\\s+)?[^\\s"\x27&,}\\]]+',
      caseSensitive: false);

  /// Apakah [key] (nama header/field) membawa rahasia.
  static bool isSensitiveKey(String key) {
    final k = key.toLowerCase();
    return k.contains('token') ||
        k.contains('password') ||
        k.contains('secret') ||
        k.contains('authorization') ||
        k == 'api_key' ||
        k == 'apikey' ||
        k == 'api-key';
  }

  /// Salinan [value] (Map/List bersarang) dengan nilai key sensitif diganti
  /// `***`. Tidak mengubah objek asli.
  static Object? redactValue(Object? value) {
    if (value is Map) {
      return {
        for (final e in value.entries)
          e.key: isSensitiveKey('${e.key}') ? '***' : redactValue(e.value),
      };
    }
    if (value is List) return value.map(redactValue).toList();
    return value;
  }

  static final _bearer =
      RegExp(r'\b(bearer\s+)[\w.~+/=-]{8,}', caseSensitive: false);

  /// Redaksi teks bebas. Tidak mengurai JSON yang tersimpan sebagai string
  /// (mis. isi `extras`/`payload`): hanya pola `key: nilai` / `key=nilai`
  /// dan nilai `Bearer ...`.
  static String redact(String text) => text
      .replaceAllMapped(_quoted, (m) => '${m[1]}***')
      .replaceAllMapped(_bare, (m) => '${m[1]}***')
      .replaceAllMapped(_bearer, (m) => '${m[1]}***');

  void log(String str) {
    if (enabled) print(redact(str));
  }

  void debug(dynamic data) {
    if (enabled) print(redact(data.toString()));
  }
}

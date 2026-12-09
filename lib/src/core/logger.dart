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
  static String redact(String text) => text
      .replaceAllMapped(RegExp(r'(token=)[^&\s\x27"]+'), (m) => '${m[1]}***')
      .replaceAllMapped(
          RegExp(r'(["\x27]?token["\x27]?\s*:\s*["\x27])[^"\x27]+'),
          (m) => '${m[1]}***');

  void log(String str) {
    if (enabled) print(redact(str));
  }

  void debug(dynamic data) {
    if (enabled) print(redact(data.toString()));
  }
}

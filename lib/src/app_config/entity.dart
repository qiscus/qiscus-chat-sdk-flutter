part of qiscus_chat_sdk.usecase.app_config;

Option<T> optionFromJson<T extends Object?>(T json) {
  if ((json is String) && json.isEmpty) {
    return Option<T>.none();
  }
  return Option<T>.fromNullable(json);
}

/// Hanya `both` dan `phoenix` yang dikenal; sisanya (hilang, `mqtt`, nilai
/// asing) menjadi `mqtt`.
String parseRealtimeTransport(Object? value) =>
    value == 'both' || value == 'phoenix' ? value as String : 'mqtt';

class AppConfig {
  final Option<String> baseUrl;
  final Option<String> brokerLbUrl;
  final Option<String> brokerUrl;
  final Option<bool> enableEventReport;
  final Option<bool> enableRealtime;
  final Option<bool> enableRealtimeCheck;
  final Option<Json> extras;
  final Option<int> syncInterval;
  final Option<int> syncOnConnect;
  final Option<bool> enableSync;
  final Option<bool> enableSyncEvent;

  /// `realtime_transport` / `realtime_url` (gateway Phoenix). Selalu terisi:
  /// field yang hilang atau tidak dikenal menjadi `mqtt` / string kosong.
  final String realtimeTransport;
  final String realtimeUrl;

  AppConfig({
    required this.baseUrl,
    required this.brokerLbUrl,
    required this.brokerUrl,
    required this.enableEventReport,
    required this.enableRealtime,
    required this.enableRealtimeCheck,
    required this.extras,
    required this.syncInterval,
    required this.syncOnConnect,
    required this.enableSync,
    required this.enableSyncEvent,
    this.realtimeTransport = 'mqtt',
    this.realtimeUrl = '',
  });

  factory AppConfig.fromJson(Json json) {
    return AppConfig(
      baseUrl: optionFromJson<String>(json['base_url'] as String),
      brokerLbUrl: optionFromJson<String>(json['broker_lb_url'] as String),
      brokerUrl: optionFromJson(json['broker_url'] as String),
      enableEventReport: optionFromJson(json['enable_event_report'] as bool),
      enableRealtime: optionFromJson(json['enable_realtime'] as bool),
      enableRealtimeCheck:
          optionFromJson(json['enable_realtime_check'] as bool),
      syncInterval: optionFromJson(json['sync_interval'] as int),
      syncOnConnect: optionFromJson(json['sync_on_connect'] as int),
      extras: ((dynamic extras) {
        if ((extras is String) && extras.isNotEmpty) {
          return decodeJson(extras);
        } else {
          return Option<Json>.none();
        }
      })(json['extras']),
      enableSync: optionFromJson(json['enable_sync'] as bool?) //
          .map((t) => t ?? false),
      enableSyncEvent: optionFromJson(json['enable_sync_event'] as bool?) //
          .map((t) => t ?? true),
      realtimeTransport: parseRealtimeTransport(json['realtime_transport']),
      realtimeUrl: json['realtime_url'] is String
          ? (json['realtime_url'] as String).trim()
          : '',
    );
  }

  State<Storage, void> hydrate() {
    return State<Storage, void>((s) {
      baseUrl.match(() {}, (it) => s.baseUrl = it);
      brokerLbUrl.match(() {}, (it) => s.brokerLbUrl = it);
      brokerUrl.match(() {}, (it) => s.brokerUrl = it);
      enableEventReport.match(() {}, (it) => s.enableEventReport = it);
      enableRealtime.match(() {}, (it) => s.isRealtimeEnabled = it);
      enableRealtimeCheck.match(() {}, (it) => s.isRealtimeCheckEnabled = it);
      syncInterval.match(() {}, (it) => s.syncInterval = it.milliseconds);
      syncOnConnect.match(
        () {},
        (it) => s.syncIntervalWhenConnected = it.milliseconds,
      );
      extras.match(() {}, (it) => s.configExtras = it);
      enableSync.match(() {}, (v) => s.isSyncEnabled = v);
      enableSyncEvent.match(() {}, (v) => s.isSyncEventEnabled = v);
      s.realtimeTransport = realtimeTransport;
      s.realtimeUrl = realtimeUrl;

      return Tuple2(null, s);
    });
  }
}

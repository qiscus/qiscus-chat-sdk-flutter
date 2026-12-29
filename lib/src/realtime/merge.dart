import 'dart:async';
import 'dart:convert';

import '../impls/mqtt-impls.dart' show QMqttMessage;

/// Gabungkan event dari N sumber push menjadi satu stream broadcast.
///
/// Pada mode dengan lebih dari satu sumber (`both`) event yang sama datang
/// dari dua jalur. Pesan baru sudah dibuang oleh `_SeenMessageIds` (per id),
/// tetapi update/notifikasi/receipt/typing tidak punya id. Event dengan
/// topic+payload sama yang datang dari sumber BERBEDA dalam [window] dianggap
/// salinan dan dibuang; pengulangan dari sumber yang sama (mis. typing `1`
/// dua kali) tetap diteruskan. Sumber dikenali dari nama adapter.
///
/// Sumber bisa dipasang/dilepas saat runtime ([attach]/[detach]).
class RealtimeMerger {
  RealtimeMerger({
    bool Function()? dedupeActive,
    this.window = const Duration(seconds: 3),
    this.now = DateTime.now,
  }) {
    _dedupeActive = dedupeActive ?? () => _sources.length > 1;
    _controller = StreamController<QMqttMessage>.broadcast(
      sync: true,
      onListen: () {
        _listening = true;
        _sources.forEach(_subscribe);
      },
      onCancel: () {
        _listening = false;
        for (final sub in _subs.values) {
          sub.cancel().ignore();
        }
        _subs.clear();
        _recent.clear();
      },
    );
  }

  final Duration window;
  final DateTime Function() now;

  late final bool Function() _dedupeActive;
  late final StreamController<QMqttMessage> _controller;
  final _sources = <String, Stream<QMqttMessage>>{};
  final _subs = <String, StreamSubscription<QMqttMessage>>{};
  final _recent = <String, _Recent>{};
  bool _listening = false;

  Stream<QMqttMessage> get stream => _controller.stream;
  Iterable<String> get sourceNames => _sources.keys;

  void attach(String name, Stream<QMqttMessage> source) {
    detach(name);
    _sources[name] = source;
    if (_listening) _subscribe(name, source);
  }

  void detach(String name) {
    _sources.remove(name);
    _subs.remove(name)?.cancel().ignore();
  }

  void _subscribe(String name, Stream<QMqttMessage> source) {
    _subs[name] = source.listen(
      (m) => _emit(m, name),
      onError: _controller.addError,
    );
  }

  // Topic sisi user (`<token>/c`, `/update`, `/n`) berbeda antar sumber;
  // samakan. Topic room identik di semua sumber.
  String? _keyOf(QMqttMessage m) {
    final parts = m.topic.split('/');
    if (parts.first == 'r') return '${m.topic}|${m.payload}';
    // Presence `u/<id>/s`, payload `<1|0>:<ts>`: sumber berbeda punya ts
    // berbeda, jadi yang dibandingkan hanya statusnya.
    if (parts.length == 3 && parts[0] == 'u' && parts[2] == 's') {
      return '${m.topic}|${m.payload.split(':').first}';
    }
    if (parts.length == 2 && const {'c', 'update', 'n'}.contains(parts[1])) {
      return '${parts[1]}|${m.payload}';
    }
    return null;
  }

  void _emit(QMqttMessage m, String source) {
    if (_dedupeActive()) {
      final key = _keyOf(m);
      if (key != null) {
        final t = now();
        final prev = _recent[key];
        if (prev != null &&
            !prev.sources.contains(source) &&
            t.difference(prev.at) < window) {
          // Salinan dari sumber lain: buang. Catatan dihapus setelah semua
          // sumber terlihat, supaya sumber ke-3 juga tidak lolos.
          prev.sources.add(source);
          if (prev.sources.length >= _sources.length) _recent.remove(key);
          return;
        }
        _recent[key] = _Recent({source}, t);
        if (_recent.length > 500) {
          _recent.removeWhere((_, v) => t.difference(v.at) >= window);
        }
      }
    } else if (_recent.isNotEmpty) {
      _recent.clear();
    }
    _controller.add(m);
  }
}

class _Recent {
  const _Recent(this.sources, this.at);

  final Set<String> sources;
  final DateTime at;
}

/// Versi N sumber, kunci = nama. Pada mode `mqtt` (satu sumber) hanya
/// meneruskan event apa adanya.
Stream<QMqttMessage> mergeRealtimeSources(
  Map<String, Stream<QMqttMessage>> sources, {
  bool Function()? dedupeActive,
  Duration window = const Duration(seconds: 3),
  DateTime Function() now = DateTime.now,
}) {
  final merger =
      RealtimeMerger(dedupeActive: dedupeActive, window: window, now: now);
  sources.forEach(merger.attach);
  return merger.stream;
}

/// Pembungkus 2 argumen (MQTT + Phoenix) untuk pemanggil lama.
Stream<QMqttMessage> mergeRealtimeUpdates(
  Stream<QMqttMessage> mqtt,
  Stream<QMqttMessage> phoenix, {
  required bool Function() dedupeActive,
  Duration window = const Duration(seconds: 3),
  DateTime Function() now = DateTime.now,
}) {
  return mergeRealtimeSources(
    {'mqtt': mqtt, 'phoenix': phoenix},
    dedupeActive: dedupeActive,
    window: window,
    now: now,
  );
}

/// JSON dengan key object diurutkan rekursif (sama dengan `canonical` di
/// sdk-js): urutan key dari MQTT dan dari gateway (Jason) bisa berbeda.
String canonicalJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(value[k])}').join(',')}}';
  }
  if (value is List) return '[${value.map(canonicalJson).join(',')}]';
  return jsonEncode(value);
}

/// Dedupe custom event antar transport (mode `both`), mengikuti sdk-js:
/// kunci = room + JSON kanonik dari `data` saja (pengirim tidak ikut: MQTT
/// membawa user id aplikasi, gateway email token). Salinan dari transport
/// LAIN dalam [ttl] dibuang; pengulangan dari transport yang sama adalah
/// event baru. Konsekuensi yang diterima: dua pengirim berbeda dengan data
/// identik dalam [ttl] melebur jadi satu.
class CustomEventDeduper {
  CustomEventDeduper({
    this.ttl = const Duration(seconds: 5),
    this.now = DateTime.now,
  });

  final Duration ttl;
  final DateTime Function() now;
  final _seen = <String, _CustomSeen>{};

  /// `true` bila event ini salinan dari transport lain.
  bool isCrossTransportCopy(int roomId, Object? data, String source) {
    final String key;
    try {
      key = '$roomId:${canonicalJson(data)}';
    } catch (_) {
      return false;
    }
    final t = now();
    if (_seen.length > 5000) {
      _seen.removeWhere((_, v) => !v.expiry.isAfter(t));
    }
    final prev = _seen[key];
    if (prev != null && prev.expiry.isAfter(t) && prev.source != source) {
      return true;
    }
    _seen[key] = _CustomSeen(source, t.add(ttl));
    return false;
  }
}

class _CustomSeen {
  const _CustomSeen(this.source, this.expiry);

  final String source;
  final DateTime expiry;
}

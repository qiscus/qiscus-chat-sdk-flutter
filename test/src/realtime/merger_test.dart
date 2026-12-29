import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:qiscus_chat_sdk/src/impls/mqtt-impls.dart';
import 'package:qiscus_chat_sdk/src/realtime/merge.dart';

void main() {
  test('CustomEventDeduper: key is room + canonical data (sender and key '
      'order ignored), 5 s ttl, cross transport only', () {
    var t = DateTime(2026);
    final d = CustomEventDeduper(now: () => t);
    final mqtt = {'b': 1, 'a': {'y': 2, 'x': 3}};
    final gw = {'a': {'x': 3, 'y': 2}, 'b': 1};
    expect(d.isCrossTransportCopy(1, mqtt, 'mqtt'), isFalse);
    expect(d.isCrossTransportCopy(1, gw, 'phoenix'), isTrue);
    // repeats from the transport that came first are new events (as in
    // sdk-js the entry is not refreshed by the dropped copy)
    expect(d.isCrossTransportCopy(1, mqtt, 'mqtt'), isFalse);
    expect(d.isCrossTransportCopy(1, mqtt, 'mqtt'), isFalse);
    // other room / other data are different events
    expect(d.isCrossTransportCopy(2, mqtt, 'phoenix'), isFalse);
    expect(d.isCrossTransportCopy(1, {'b': 2}, 'mqtt'), isFalse);
    // after the ttl the other transport's event is new
    expect(d.isCrossTransportCopy(1, {'k': 1}, 'mqtt'), isFalse);
    t = t.add(const Duration(seconds: 4));
    expect(d.isCrossTransportCopy(1, {'k': 1}, 'phoenix'), isTrue);
    expect(d.isCrossTransportCopy(1, {'k2': 1}, 'mqtt'), isFalse);
    t = t.add(const Duration(seconds: 6));
    expect(d.isCrossTransportCopy(1, {'k2': 1}, 'phoenix'), isFalse);
    expect(canonicalJson({'b': [1, {'d': 1, 'c': null}], 'a': 'x'}),
        '{"a":"x","b":[1,{"c":null,"d":1}]}');
  });

  test('presence u/<id>/s: same state from another source is a copy even '
      'with a different ts; a flip is not', () async {
    final a = StreamController<QMqttMessage>.broadcast(sync: true);
    final b = StreamController<QMqttMessage>.broadcast(sync: true);
    final m = RealtimeMerger();
    m.attach('mqtt', a.stream);
    m.attach('phoenix', b.stream);
    final got = <String>[];
    final sub = m.stream.listen((e) => got.add(e.payload));
    a.add(QMqttMessage('u/bob/s', '1:1000'));
    b.add(QMqttMessage('u/bob/s', '1:1007'));
    expect(got, ['1:1000']);
    b.add(QMqttMessage('u/bob/s', '0:1500'));
    expect(got, ['1:1000', '0:1500']);
    // other user is independent
    b.add(QMqttMessage('u/amy/s', '1:1600'));
    expect(got.last, '1:1600');
    await sub.cancel();
  });

  test('three sources: copy from another source inside the window is dropped',
      () async {
    final a = StreamController<QMqttMessage>.broadcast(sync: true);
    final b = StreamController<QMqttMessage>.broadcast(sync: true);
    final c = StreamController<QMqttMessage>.broadcast(sync: true);
    final m = RealtimeMerger();
    m.attach('mqtt', a.stream);
    m.attach('phoenix', b.stream);
    m.attach('other', c.stream);
    final got = <String>[];
    final sub = m.stream.listen((e) => got.add(e.payload));
    a.add(QMqttMessage('r/1/1/u/t', '1'));
    b.add(QMqttMessage('r/1/1/u/t', '1'));
    c.add(QMqttMessage('r/1/1/u/t', '1'));
    expect(got, ['1']);
    // detach leaves one source: dedupe is off, repeats pass.
    m.detach('phoenix');
    m.detach('other');
    a.add(QMqttMessage('r/1/1/u/t', '1'));
    a.add(QMqttMessage('r/1/1/u/t', '1'));
    expect(got, ['1', '1', '1']);
    await sub.cancel();
  });
}

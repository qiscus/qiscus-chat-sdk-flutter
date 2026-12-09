import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:qiscus_chat_sdk/src/impls/mqtt-impls.dart';
import 'package:qiscus_chat_sdk/src/realtime/merge.dart';

void main() {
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

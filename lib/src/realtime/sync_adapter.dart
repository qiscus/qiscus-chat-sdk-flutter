import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';

import '../core.dart';
import '../domain/domains.dart';
import '../impls/sync.dart';
import '../utils.dart';
import 'adapter.dart';

/// Polling REST `sync` + `sync_event`. Bukan transport push: tidak punya room
/// atau typing, dan keluarannya `QMessage`/`QRealtimeEvent`.
///
/// Loop polling hanya jalan selama ada listener ([messages]/[events]) dan
/// selama adapter `enabled` (diatur [start]/[stop]).
class SyncRealtimeAdapter implements QRealtimeAdapter {
  SyncRealtimeAdapter({
    required this.storage,
    required this.dio,
    required this.logger,
    required this.errors,
    required this.interval,
    this.onMessage,
    this.onEvent,
  });

  final Storage storage;
  final Dio dio;
  final Logger logger;
  final StreamController<QError> errors;

  /// Interval polling saat ini; disuntik koordinator.
  final Duration Function() interval;

  /// Tujuan hasil `synchronize()`/`synchronizeEvent()`/`syncNow()`.
  final void Function(QMessage message)? onMessage;
  final void Function(QRealtimeEvent event)? onEvent;

  bool _enabled = true;
  final QRealtimeState _state = QRealtimeState.connected;
  final _stateController = StreamController<QRealtimeState>.broadcast();
  final _timers = <Timer>{};

  @override
  String get name => 'sync';

  @override
  QRealtimeState get state => _enabled ? _state : QRealtimeState.stopped;

  @override
  Stream<QRealtimeState> get stateChanges => _stateController.stream;

  bool get enabled => _enabled;

  @override
  void start() {
    if (_enabled) return;
    _enabled = true;
    _stateController.add(state);
  }

  @override
  Future<void> stop() async {
    for (final timer in _timers.toList()) {
      timer.cancel();
    }
    _timers.clear();
    if (!_enabled) return;
    _enabled = false;
    _stateController.add(state);
  }

  void _fail(String what, Object error, StackTrace stackTrace) {
    logger.log('QRealtime(sync) -> $what failed: $error');
    errors.add(QError.from(error, stackTrace));
  }

  // ---- loop periodik ------------------------------------------------------

  // Bukan `async*`: generator `async*` yang sedang menunggu di `await for`
  // baru berhenti (dan `cancel()`-nya baru selesai) saat mencapai `yield`
  // berikutnya. Stream.periodic berhenti seketika saat di-cancel.
  Stream<void> interval$() {
    var accumulator = Duration(milliseconds: 0);
    return Stream.periodic(
      storage.accSyncInterval,
      (_) => storage.accSyncInterval,
    ).where((it) {
      accumulator += it;
      if (accumulator < interval()) return false;
      accumulator = Duration(milliseconds: 0);
      return true;
    });
  }

  /// Satu putaran sync REST tiap interval, hanya selama ada listener.
  ///
  /// Dulu ini generator `async*` dengan `await for`. `cancel()` pada generator
  /// seperti itu baru selesai saat body mencapai `yield` berikutnya - padahal
  /// loop ini jarang (atau, untuk sync event yang default-nya mati, tidak
  /// pernah) `yield`. Ditambah `StreamGroup.mergeBroadcast` sengaja tidak
  /// meng-cancel stream single-subscription saat listener terakhir pergi,
  /// sehingga loop dan request HTTP-nya jalan terus seumur proses. Sekarang
  /// stream-nya broadcast (di-cancel oleh `mergeBroadcast`) dan berhenti
  /// seketika: `asyncExpand` + `Stream.fromFuture` tidak menunggu `yield`.
  late final Stream<QMessage> messages = whileListened(() => interval$()
      // `storage.isLogin` WAJIB dibaca tiap putaran, bukan sekali saat stream
      // dibuat: stream ini biasanya dibuat SEBELUM `setUser()` selesai, dan
      // nilai yang terkunci `false` mematikan sync REST seumur proses.
      .where((_) => _enabled && storage.isSyncEnabled && storage.isLogin)
      .asyncExpand(
          (_) => Stream.fromFuture(_messagesOnce()).expand((it) => it)));

  /// Satu loop `sync_event` bersama untuk stream read/delivered/deleted/
  /// cleared. Dulu tiap stream punya loop sendiri yang sama-sama menggeser
  /// `lastEventId`, sehingga event yang diambil satu loop terlewat oleh loop
  /// lain. Lihat juga [messages] soal cancel.
  late final Stream<QRealtimeEvent> events = whileListened(() => interval$()
      .where((_) => _enabled && storage.isSyncEventEnabled && storage.isLogin)
      .asyncExpand((_) => Stream.fromFuture(_eventsOnce()).expand((it) => it)));

  Future<List<QMessage>> _messagesOnce() async {
    try {
      var lastMessageId =
          storage.currentUser?.lastMessageId ?? storage.lastMessageId;
      var data =
          await synchronizeImpl(lastMessageId.toString()).run(dio).runOrThrow();

      if (data.second.isNotEmpty || data.first != 0) {
        storage.setLastMessageId(data.first);
      }
      // Server mengirim batch dengan urutan menurun. Urutkan naik per
      // timestamp supaya aplikasi menerima pesan terlama lebih dulu.
      return data.second.sortedByTimestamp();
    } catch (error, stackTrace) {
      logger.log('QRealtime(sync) -> message sync failed: $error');
      errors.add(
          QError.context('Message synchronization failed', error, stackTrace));
      return [];
    }
  }

  Future<List<QRealtimeEvent>> _eventsOnce() async {
    try {
      var lastEventId = storage.currentUser?.lastEventId ?? storage.lastEventId;
      var data = await synchronizeEventImpl(lastEventId).run(dio).runOrThrow();

      // Hanya maju: respons kosong (0) atau id lama tidak memundurkan cursor.
      storage.setLastEventId(data.first);
      return data.second.toList();
    } catch (error, stackTrace) {
      logger.log('QRealtime(sync) -> event sync failed: $error');
      errors.add(
          QError.context('Event synchronization failed', error, stackTrace));
      return [];
    }
  }

  // ---- sync sesuai permintaan --------------------------------------------

  /// Sync pesan sekali, hasilnya ke [onMessage]. Tidak pernah melempar.
  Future<void> synchronize({String? lastMessageId}) async {
    // Tanpa argumen, pakai cursor yang sama dengan loop sync. Dulu `null`
    // diteruskan apa adanya sehingga parameter `last_received_comment_id`
    // hilang dari request dan cursor diabaikan.
    var cursor = lastMessageId ??
        (storage.currentUser?.lastMessageId ?? storage.lastMessageId)
            .toString();
    try {
      var r = await synchronizeImpl(cursor).run(dio).runOrThrow();
      // `setLastMessageId` hanya maju dan ikut memperbarui
      // `currentUser.lastMessageId`, yang dibaca lebih dulu oleh loop sync.
      // Respons kosong (0) atau id lama tidak memundurkan cursor.
      storage.setLastMessageId(r.first);
      r.second.sortedByTimestamp().forEach((m) => onMessage?.call(m));
    } catch (error, stackTrace) {
      _fail('synchronize', error, stackTrace);
    }
  }

  /// Sync event sekali, hasilnya ke [onEvent]. Tidak pernah melempar.
  Future<void> synchronizeEvent({String? lastEventId}) async {
    // Tanpa argumen, pakai cursor yang sama dengan loop sync event.
    var cursor = int.tryParse(lastEventId ?? '') ??
        (storage.currentUser?.lastEventId ?? storage.lastEventId);
    try {
      var r = await synchronizeEventImpl(cursor).run(dio).runOrThrow();
      // Dulu hasilnya dibuang: event tidak pernah sampai ke stream SDK dan
      // cursor tidak maju. Cursor hanya maju, sama seperti loop sync event.
      storage.setLastEventId(r.first);
      r.second.forEach((e) => onEvent?.call(e));
    } catch (error, stackTrace) {
      _fail('synchronizeEvent', error, stackTrace);
    }
  }

  /// Tunggu acak `0..maxJitter`, lalu `synchronize` + `synchronizeEvent`
  /// (event hanya bila diaktifkan di config). Dipakai adapter lain (resync,
  /// LIVE entered, reconnect, pergantian transport).
  Future<void> syncNow({
    Duration maxJitter = Duration.zero,
    Random? random,
  }) async {
    if (!_enabled || !storage.isLogin) return;
    if (maxJitter > Duration.zero) {
      final ms = (random ?? Random()).nextInt(maxJitter.inMilliseconds + 1);
      final completer = Completer<void>();
      late final Timer timer;
      timer = Timer(Duration(milliseconds: ms), () {
        _timers.remove(timer);
        completer.complete();
      });
      _timers.add(timer);
      await completer.future;
      if (!_enabled || !storage.isLogin) return;
    }
    await synchronize();
    if (storage.isSyncEventEnabled) await synchronizeEvent();
  }
}

/// Stream broadcast yang menjalankan [source] hanya selama ada listener:
/// di-listen saat listener pertama datang, di-cancel saat listener terakhir
/// pergi, dan dibuat ulang bila ada listener lagi.
///
/// `StreamGroup.mergeBroadcast` hanya meng-cancel stream anggota yang
/// broadcast; stream single-subscription dibiarkan jalan terus.
Stream<T> whileListened<T>(Stream<T> Function() source) {
  StreamSubscription<T>? subscription;
  late StreamController<T> controller;
  controller = StreamController<T>.broadcast(
    onListen: () {
      subscription = source().listen(
        controller.add,
        onError: controller.addError,
      );
    },
    onCancel: () {
      subscription?.cancel().ignore();
      subscription = null;
    },
  );
  return controller.stream;
}

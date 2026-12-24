// Listenin NE ZAMAN istendiği: birleştirme, bekleyip yineleme, 10 dk uzlaştırması, görünürlük ve telefonda saklama.
import 'dart:async';
import 'dart:math';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/session_store.dart';
import 'package:bilpark/core/street_feed.dart';
import 'package:bilpark/core/sync_event.dart';

Map<String, dynamic> _row(int id, String plate, {int zone = 1}) => {
      'id': id, 'currentPlate': plate, 'side': 'LEFT', 'entryTime': '2026-12-24T10:00:00', //
      'currentType': 'SMALL', 'zone': {'id': zone}, 'street': 'S', 'accumulatedDebt': 0.0, 'hasSubscription': false,
    };

SyncEvent _entered(int v, Map<String, dynamic>? spot, {int zone = 1}) =>
    SyncEvent(version: v, type: 'VEHICLE_ENTERED', scope: 'ZONE', zoneId: zone, street: 'S', payload: {'spot': ?spot});

class _Rig {
  final FakeAsync async;
  final DateTime start = DateTime(2026, 12, 24, 12);
  late final StreetFeed feed;
  int calls = 0;
  List<Map<String, dynamic>> server = [];
  int? version = 10;
  ApiException? error;
  Completer<void>? hold;

  _Rig(this.async) {
    feed = StreetFeed(
      street: 'S',
      zoneId: 1,
      now: now,
      rng: Random(1),
      fetch: (street, {required background}) async {
        calls++;
        final e = error;
        final r = (rows: List<dynamic>.of(server), version: version);
        await hold?.future;
        if (e != null) throw e;
        return r;
      },
    );
    feed.store.cursor.reset(10);
    feed.setVisible(true);
  }

  DateTime now() => start.add(async.elapsed);
  List<Object?> get plates => feed.rows.value.map((r) => r['currentPlate']).toList();
  void after(Duration d) => async.elapse(d);
}

void _run(void Function(_Rig r) body) => fakeAsync((async) {
      final r = _Rig(async);
      body(r);
      r.feed.dispose();
      expect(async.pendingTimers, isEmpty);
    });

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SessionStore.clear();
  });

  test('başlangıçta tek liste; sonra 100 giriş ve kendi işlemimiz istek doğurmaz', () => _run((r) {
        r.server = [_row(1, 'A')];
        r.feed.resync();
        r.after(const Duration(milliseconds: 10));
        expect(r.plates, ['A']);
        for (var i = 0; i < 100; i++) {
          r.feed.onEvent(_entered(11 + i, _row(100 + i, 'P$i')));
        }
        r.feed.checkedIn(_row(500, 'KENDI'), sentAt: r.now());
        r.feed.left(1);
        r.after(const Duration(minutes: 5));
        expect(r.plates, hasLength(101));
        expect(r.calls, 1);
      }));

  test('eski sunucu: art arda girişler birleştirilmiş tek okuma', () => _run((r) {
        r.version = null;
        r.feed.resync();
        r.after(const Duration(seconds: 5));
        r.calls = 0;
        for (var i = 0; i < 10; i++) {
          r.feed.onEvent(_entered(11 + i, null));
        }
        r.after(const Duration(seconds: 1));
        expect(r.calls, 1);
        r.after(const Duration(seconds: 30));
        expect(r.calls, 1);
      }));

  test('10 dk uzlaştırması: yalnızca liste görünürken; görünmezken biriken, dönünce tek istek', () => _run((r) {
        r.feed.resync();
        r.after(const Duration(minutes: 9, seconds: 59));
        expect(r.calls, 1);
        r.after(const Duration(minutes: 1, seconds: 5));
        expect(r.calls, 2);
        r.feed.setVisible(false);
        r.after(const Duration(hours: 2));
        expect(r.calls, 2);
        r.feed.setVisible(true);
        r.after(const Duration(seconds: 1));
        expect(r.calls, 3);
        r.feed.setVisible(false); // hızlı gidiş dönüş istek doğurmaz
        r.feed.setVisible(true);
        r.after(const Duration(minutes: 2));
        expect(r.calls, 3);
      }));

  test('liste alınamazsa artan beklemeyle yinelenir; bağlantı dönünce beklenmez', () => _run((r) {
        r.error = const ApiException(null, 'NETWORK', 'yok');
        r.feed.resync();
        r.after(const Duration(minutes: 5));
        expect(r.calls, inInclusiveRange(4, 12)); // 5, 10, 20, 40... sn (jitterli), en çok 2 dk arayla
        final before = r.calls;
        r.error = null;
        r.server = [_row(1, 'A')];
        r.feed.onOnline();
        r.after(const Duration(milliseconds: 500));
        expect(r.calls, before + 1);
        expect(r.plates, ['A']);
      }));

  test('sunucu yoğunsa (503) bağlantı dönse de bekleme süresine uyulur', () => _run((r) {
        r.error = const ApiException(503, 'SERVER_BUSY', 'yoğun', retryAfter: Duration(seconds: 30));
        r.feed.resync();
        r.after(const Duration(seconds: 1));
        r.feed.onOnline();
        r.after(const Duration(seconds: 28));
        expect(r.calls, 1);
        r.after(const Duration(seconds: 3));
        expect(r.calls, 2);
      }));

  test('RESET uçuştaki yanıtı atar ve listeyi bir kez daha alır; aynı anda iki istek olmaz', () => _run((r) {
        r.server = [_row(1, 'ESKI')];
        r.hold = Completer();
        r.feed.resync();
        r.after(const Duration(milliseconds: 10));
        r.server = [_row(2, 'YENI')];
        r.feed.resync();
        r.after(const Duration(seconds: 5));
        expect(r.calls, 1);
        r.hold!.complete();
        r.after(const Duration(milliseconds: 10));
        expect(r.calls, 2);
        expect(r.plates, ['YENI']);
      }));

  test('RESET\'ten önce gönderilmiş girişin yanıtı satır eklemez, liste sorulur', () => _run((r) {
        final sentAt = r.now();
        r.after(const Duration(seconds: 1));
        r.feed.resync();
        r.after(const Duration(seconds: 10));
        r.calls = 0;
        r.feed.checkedIn(_row(5, 'CIKMIS'), sentAt: sentAt);
        expect(r.plates, isEmpty);
        r.after(const Duration(seconds: 1));
        expect(r.calls, 1);
      }));

  test('başka bölümün olayı ve satırı alınmaz; bölüm seçilmemişse cadde eşleşir', () => _run((r) {
        r.server = [_row(1, 'A'), _row(2, 'B', zone: 2)];
        r.feed.resync();
        r.after(const Duration(seconds: 1));
        r.feed.onEvent(_entered(11, _row(3, 'C', zone: 2), zone: 2));
        expect(r.plates, ['A']);
        final all = StreetFeed(street: 'S');
        expect(all.isMine(_entered(1, null, zone: 2)), isTrue);
        expect(all.isMine(const SyncEvent(version: 1, type: 'VEHICLE_ENTERED', zoneId: 2, street: 'T')), isFalse);
        all.dispose();
      }));

  test('telefonda saklanan liste: saatiyle gösterilir, sunucudan liste gelince işaret kalkar', () => _run((r) {
        SessionStore.open(SessionRecord(
            user: 'ayse', streetCode: 'S', streetName: 'S', zoneId: 1, day: istanbulDay(r.now())));
        r.after(Duration.zero);
        r.server = [_row(1, 'A')];
        r.feed.resync();
        r.after(const Duration(seconds: 4)); // 3 sn sonra yazılır
        final saved = r.start.add(const Duration());

        final next = StreetFeed(street: 'S', zoneId: 1, now: r.now, fetch: (_, {required background}) async => (rows: [_row(2, 'B')], version: 12));
        next.restore();
        r.after(const Duration(milliseconds: 1));
        expect(next.rows.value.single['currentPlate'], 'A');
        expect(next.known.value, isTrue);
        expect(next.restoredAsOf.value!.difference(saved).inSeconds, lessThanOrEqualTo(1));
        next.setVisible(true);
        next.resync();
        r.after(const Duration(seconds: 1));
        expect(next.rows.value.single['currentPlate'], 'B');
        expect(next.restoredAsOf.value, isNull);
        next.dispose();
      }));
}

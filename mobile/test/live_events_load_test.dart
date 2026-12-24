// Kabuk ve canlı olaylar: hangi olay hangi isteği doğurur. Yeni sunucuda araç olayları liste istemez; eski sunucuda
// bugünkü birleştirilmiş okuma sürer. Okumalar yalnızca görünen sekme için ve uygulama öndeyken yapılır.
import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/exit_journal.dart';
import 'package:bilpark/core/live_sync.dart';
import 'package:bilpark/widgets/vehicle_card.dart';
import 'fake_backend.dart';
import 'shell.dart';

const _filter = 'GET /parking/filter';
const _history = 'GET /parking/history';
const _summary = 'GET /me/summary';

void _lifecycle(WidgetTester t, List<AppLifecycleState> states) => states.forEach(t.binding.handleAppLifecycleStateChanged);
void _toBackground(WidgetTester t) =>
    _lifecycle(t, [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
void _toFront(WidgetTester t) =>
    _lifecycle(t, [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);

void main() {
  for (final modern in [true, false]) {
    final kind = modern ? 'yeni sunucu' : 'eski sunucu';

    testWidgets('$kind: açılışta liste, araç tipi ve özet birer kez; liste /sync\'ten SONRA istenir', (t) async {
      final s = FakeBackend(modern: modern);
      await withOfficer(t, s, () async {
        expect(s.count(_filter), 1);
        expect(s.count('GET /vehicle-types'), 1);
        expect(s.count('GET /tariff/current'), 1);
        expect(s.count(modern ? _summary : _history), 1);
        expect(s.requests.indexOf(_filter), greaterThan(s.requests.indexOf('GET /sync')));
      });
    });

    testWidgets('$kind: başkalarının çıkışı aracı düşürür; liste de özet de istenmez', (t) async {
      final s = FakeBackend(modern: modern);
      for (var i = 0; i < 5; i++) {
        s.enter('34AAA10$i');
      }
      await withOfficer(t, s, () async {
        s.requests.clear();
        s.leave('34AAA100');
        s.leave('34AAA101', type: 'RUNAWAY');
        s.leave('34AAA102', type: 'CANCELLED');
        await t.pump(const Duration(milliseconds: 50));
        expect(platesOf(t), ['34AAA103', '34AAA104']);
        await elapse(t, s, const Duration(seconds: 10));
        expect(s.requests, isEmpty);
      });
    });
  }

  testWidgets('yeni sunucu: 30 giriş, kendi giriş, çıkış ve kaçağımız liste istemez', (t) async {
    final s = FakeBackend();
    await withOfficer(t, s, () async {
      s.requests.clear();
      for (var i = 0; i < 30; i++) {
        s.enter('34AAA${100 + i}');
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(platesOf(t), hasLength(30));
      unawaited(mapOf(t).checkInVehicle('34BBB200', 'SMALL', 'RIGHT'));
      await pumpFor(t, 500);
      expect(platesOf(t).where((p) => p == '34BBB200'), hasLength(1));

      for (final (plate, kind) in [('34AAA100', ExitKind.checkOut), ('34AAA101', ExitKind.runaway)]) {
        final row = mapOf(t).activeVehicles.firstWhere((r) => r['currentPlate'] == plate);
        await exitJournal.begin(ExitIntent(
            kind: kind, plate: plate, method: 'CASH', amount: 50, spotId: row['id'] as int, entryTime: '${row['entryTime']}', username: 'ayse.k'));
        await elapse(t, s, const Duration(seconds: 8));
      }
      expect(platesOf(t), hasLength(29));
      expect(s.count(_filter), 0);
      expect(s.count(_summary), 2); // yalnızca kendi iki çıkışımızdan sonra
    });
  });

  testWidgets('yeni sunucu: bir araç girince yalnızca onun kartı çizilir', (t) async {
    final s = FakeBackend();
    for (var i = 0; i < 4; i++) {
      s.enter('34AAA10$i', side: i.isEven ? 'LEFT' : 'RIGHT');
    }
    await withOfficer(t, s, () async {
      await t.tap(find.text('Cadde'));
      await pumpFor(t, 600);
      VehicleCard.builds = 0;
      s.enter('34NEW999');
      await pumpFor(t, 300);
      expect(find.text('34 NEW 999'), findsOneWidget);
      expect(VehicleCard.builds, 1);
    });
  });

  testWidgets('eski sunucu: 30 giriş birleştirilmiş 1-3 okumayla ekrana gelir; özet ve araç tipi istenmez', (t) async {
    final s = FakeBackend(modern: false);
    await withOfficer(t, s, () async {
      s.requests.clear();
      for (var i = 0; i < 30; i++) {
        s.enter('34AAA${100 + i}');
        await t.pump(const Duration(milliseconds: 100));
      }
      await elapse(t, s, const Duration(seconds: 6));
      expect(platesOf(t), hasLength(30));
      expect(s.count(_filter), inInclusiveRange(1, 3));
      expect(s.requests.toSet(), {_filter});
    });
  });

  testWidgets('eski sunucu: 60 sn boyunca saniyede 2 giriş, okuma pencere başına bir', (t) async {
    final s = FakeBackend(modern: false);
    await withOfficer(t, s, () async {
      s.requests.clear();
      for (var i = 0; i < 120; i++) {
        s.enter('34AAA${100 + i}');
        await t.pump(const Duration(milliseconds: 500));
        if (i % 50 == 49) s.heartbeat();
      }
      await t.pump(const Duration(seconds: 4));
      expect(s.count(_filter), inInclusiveRange(11, 26)); // 60 sn / 2,5 sn
    });
  });

  testWidgets('eski sunucu: okuma uçuştayken gelen giriş kaybolmaz, bir kez daha okunur', (t) async {
    final s = FakeBackend(modern: false);
    await withOfficer(t, s, () async {
      s.requests.clear();
      s.filterHold = Completer();
      s.enter('34AAA100');
      await elapse(t, s, const Duration(seconds: 1));
      expect(s.count(_filter), 1);
      s.enter('34AAA101'); // bu giriş uçuştaki yanıtta yok
      await elapse(t, s, const Duration(seconds: 5));
      expect(s.count(_filter), 1); // üst üste binmez
      s.filterHold!.complete();
      s.filterHold = null;
      await elapse(t, s, const Duration(seconds: 5));
      expect(s.count(_filter), 2);
      expect(platesOf(t), ['34AAA100', '34AAA101']);
    });
  });

  testWidgets('eski sunucu: tazeleme 503 alınca hemen yinelenmez; unutulmaz, 8-16 sn sonra bir kez daha denenir', (t) async {
    final s = FakeBackend(modern: false);
    await withOfficer(t, s, () async {
      s.requests.clear();
      s.filterStatus = 503;
      s.enter('34AAA100');
      await elapse(t, s, const Duration(seconds: 7));
      expect(s.count(_filter), 1);
      s.filterStatus = null;
      await elapse(t, s, const Duration(seconds: 11));
      expect(s.count(_filter), 2);
      expect(platesOf(t), ['34AAA100']);
    });
  });

  testWidgets('eski sunucu: görünmeyen sekme için istek yok; ana sayfaya dönünce bir kez', (t) async {
    final s = FakeBackend(modern: false);
    await withOfficer(t, s, () async {
      await t.tap(find.text('Geçmiş'));
      await elapse(t, s, const Duration(seconds: 2));
      s.requests.clear();
      for (var i = 0; i < 20; i++) {
        s.enter('34AAA${100 + i}');
        await t.pump(const Duration(milliseconds: 200));
      }
      await elapse(t, s, const Duration(seconds: 6));
      expect(s.requests, isEmpty);
      await t.tap(find.text('Ana sayfa'));
      await elapse(t, s, const Duration(seconds: 1));
      expect(s.count(_filter), 1);
    });
  });

  testWidgets('sekme değiştirmek liste istemez', (t) async {
    final s = FakeBackend();
    await withOfficer(t, s, () async {
      s.requests.clear();
      for (final tab in ['Cadde', 'Ana sayfa', 'Cadde', 'Ana sayfa']) {
        await t.tap(find.text(tab));
        await elapse(t, s, const Duration(seconds: 90));
      }
      expect(s.requests, isEmpty);
    });
  });

  testWidgets('RESET: araçlar, tarife ve özet baştan alınır; ekran arada boşalmaz', (t) async {
    final s = FakeBackend()..enter('34AAA100');
    await withOfficer(t, s, () async {
      s.requests.clear();
      s.filterHold = Completer();
      s.reset();
      await pumpFor(t, 300);
      expect(platesOf(t), ['34AAA100']);
      s.filterHold!.complete();
      await elapse(t, s, const Duration(seconds: 3));
      expect(s.count(_filter), 1);
      expect(s.count('GET /tariff/current'), 1);
      expect(s.count(_summary), 1);
    });
  });

  testWidgets('arka plan: 60 sn sonra akış kapanır ve hiç istek yapılmaz; öne gelince son sürümden sürer, liste istenmez', (t) async {
    final s = FakeBackend()..enter('34AAA100');
    await withOfficer(t, s, () async {
      s.requests.clear();
      _toBackground(t);
      await elapse(t, s, const Duration(seconds: 50));
      expect(s.streaming, isTrue); // kısa çıkış bağlantıyı koparmaz
      await elapse(t, s, const Duration(seconds: 15));
      expect(s.streaming, isFalse);
      final seen = liveSync.version;
      s.enter('34AAA101');
      s.leave('34AAA100');
      await elapse(t, s, const Duration(minutes: 30));
      expect(s.requests, isEmpty);

      _toFront(t);
      await elapse(t, s, const Duration(seconds: 3));
      expect(platesOf(t), ['34AAA101']);
      expect(s.requests.where((r) => r != 'GET /events'), isEmpty);
      expect(s.raw.last.url.queryParameters['since'], '$seen');
      expect(liveSync.status.value, LiveStatus.online);
    });
  });
}

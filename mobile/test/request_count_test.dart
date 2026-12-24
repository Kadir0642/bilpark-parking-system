// Betiklenmiş bir saatin istek tablosu: 40 araç başkalarınca girer, 40'ı çıkar, 10 kendi işlemimiz (5 giriş, 5 ödeme),
// 4 sekme geçişi, 2 kopma. Tablo çıktıya yazılır.
// Aynı dosya eski istemcide de koşar (öncesi/sonrası karşılaştırması):  --dart-define=YALNIZ_SAY=true
import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/exit_journal.dart';
import 'package:bilpark/core/live_sync.dart';
import 'package:bilpark/core/theme.dart';
import 'package:bilpark/main.dart';
import 'package:bilpark/screens/parking_map_screen.dart';
import 'fake_backend.dart';

const _onlyCount = bool.fromEnvironment('YALNIZ_SAY');

void main() {
  for (final modern in [true, false]) {
    testWidgets('bir saatlik istek tablosu, ${modern ? 'yeni' : 'eski'} sunucu', (t) async {
      t.view.physicalSize = const Size(1080, 2200);
      t.view.devicePixelRatio = 2.5;
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({});
      ApiClient.resetCache();
      AppConstants.clearAuth();
      AppConstants.currentUser = 'ayse.k';
      entryQueue.items.value = [];
      exitJournal.items.value = [];
      final prev = FlutterError.onError;
      FlutterError.onError = (d) {
        if (!d.exceptionAsString().contains('overflowed')) prev?.call(d);
      };
      addTearDown(() => FlutterError.onError = prev);

      final s = FakeBackend(modern: modern);
      for (var i = 0; i < 20; i++) {
        s.enter('06BAS${100 + i}');
      }
      Future<void> elapse(int seconds) async {
        for (var i = 0; i < seconds; i++) {
          await t.pump(const Duration(seconds: 1));
          await t.runAsync(() => Future<void>.value()); // akış iptali kök bölgede biter; önceki istemci onu bekler
          s.second();
        }
      }

      await http.runWithClient(() async {
        await t.pumpWidget(MaterialApp(
          navigatorKey: navigatorKey,
          theme: BilParkTheme.light(),
          home: const MainContainer(
              streetCode: 'TEVFIK_BEY', streetName: 'Tevfik Bey Caddesi', zoneId: 1, zoneName: 'Tevfik Bey - Bölüm 1'),
        ));
        await elapse(10);
        final startup = List.of(s.requests);
        s.requests.clear();
        ParkingMapScreenState map() => t.state<ParkingMapScreenState>(find.byType(ParkingMapScreen, skipOffstage: false));

        // 60 dakika; her dakikada sırası gelen iş
        var entered = 0, left = 0, own = 0;
        const tabs = ['Cadde', 'Geçmiş', 'Cadde', 'Ana sayfa'];
        for (var m = 0; m < 60; m++) {
          if (m % 3 != 2) s.enter('34GIR${100 + entered++}');
          await elapse(20);
          if (m % 3 != 0) s.leave('34GIR${100 + left++}');
          await elapse(20);
          if (m % 6 == 2) {
            if (own.isEven) {
              unawaited(map().checkInVehicle('34BEN${100 + own}', 'SMALL', 'LEFT'));
            } else {
              final plate = '34BEN${100 + own - 1}';
              final row = map().activeVehicles.firstWhere((v) => v['currentPlate'] == plate);
              await exitJournal.begin(ExitIntent(
                  kind: ExitKind.checkOut, plate: plate, method: 'CASH', amount: 50, spotId: row['id'] as int?, //
                  entryTime: '${row['entryTime']}', username: 'ayse.k'));
            }
            own++;
          }
          if (m % 15 == 10) await t.tap(find.text(tabs[m ~/ 15]));
          if (m == 25 || m == 50) s.dropStreams();
          await elapse(20);
        }
        expect((entered, left, own), (40, 40, 10));

        final paths = {...startup, ...s.requests}.toList()..sort();
        final table = [
          for (final p in paths)
            '${p.padRight(28)} ${'${startup.where((x) => x == p).length}'.padLeft(6)} ${'${s.count(p)}'.padLeft(6)}',
        ];
        debugPrint('\nTABLO ${modern ? 'YENİ' : 'ESKİ'} SUNUCU${_onlyCount ? ' (önceki istemci)' : ''}\n'
            '${'istek'.padRight(28)} açılış   saat\n${table.join('\n')}\n'
            '${'TOPLAM'.padRight(28)} ${'${startup.length}'.padLeft(6)} ${'${s.requests.length}'.padLeft(6)}');

        if (!_onlyCount) {
          expect(map().activeVehicles.map((v) => v['currentPlate']).toSet(),
              s.inside.values.map((v) => v['currentPlate']).toSet());
          if (modern) {
            expect(s.count('GET /parking/filter'), lessThanOrEqualTo(6)); // yalnızca 10 dk uzlaştırması
          }
          expect(s.count('GET /sync'), 0);
        }

        await t.pumpWidget(const SizedBox());
        await liveSync.stop();
        entryQueue.stop();
        exitJournal.stop();
        await t.pump(const Duration(minutes: 1));
      }, s.client);
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}

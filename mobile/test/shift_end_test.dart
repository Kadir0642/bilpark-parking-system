// Ölçüt 4: bekleyen işlem varken vardiya bitirme. Önce işlem gider, sonra vardiya kapanır, en son token silinir.
// Ayrıca üstteki bant ve "Bekleyen kayıtlar" ekranı uçtan uca (gerçek kabukla).
import 'dart:async';
import 'dart:convert';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/exit_journal.dart';
import 'package:bilpark/core/live_sync.dart';
import 'package:bilpark/core/theme.dart';
import 'package:bilpark/core/unsent_entries.dart';
import 'package:bilpark/main.dart';
import 'package:bilpark/screens/parking_map_screen.dart';
import 'package:bilpark/screens/settings_screen.dart';
import 'package:bilpark/screens/vehicle_detail_screen.dart';
import 'package:bilpark/widgets/attention_bar.dart';
import 'durability_support.dart';

const _json = {'content-type': 'application/json; charset=utf-8'};

class _Server {
  final log = <String>[]; // "POST /parking/check-out Bearer test-secret-token"
  bool online = true;
  Future<http.Response> Function(http.Request)? onCheckOut;
  List<Map<String, dynamic>> spots = [
    {
      'id': 7,
      'currentPlate': '34ABC123',
      'currentType': 'SMALL',
      'entryTime': '2026-12-24T09:00:00',
      'side': 'LEFT',
      'hasSubscription': false,
      'zone': {'id': 1},
    }
  ];

  http.Response ok(Object body) => http.Response(jsonEncode(body), 200, headers: _json);

  http.Client client() => MockClient((req) async {
        final path = req.url.path.replaceFirst('/api', '');
        if (req.method == 'POST') log.add('POST $path ${req.headers['Authorization']}');
        if (!online) throw http.ClientException('bağlantı yok');
        switch (path) {
          case '/parking/check-out':
            return onCheckOut!(req);
          case '/parking/filter':
            return ok(spots);
          case '/parking/fee-preview':
            return ok({'plate': '34ABC123', 'entryTime': '2026-12-24T09:00:00', 'fee': 50, 'hasSubscription': false, 'segments': []});
          case '/parking/history' || '/parking/history/search' || '/streets' || '/vehicle-types':
            return ok([]);
          case '/sync':
            return ok({'version': 1});
          case '/events':
            return http.Response('', 200);
        }
        return ok({});
      });
}

void main() {
  Future<void> pumpFor(WidgetTester t, int ms) async {
    for (var i = 0; i < ms ~/ 50; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// Gerçek kabuk (MaterialApp + üst bant + MainContainer) giriş yapılmış hâlde açılır.
  Future<void> boot(WidgetTester t, _Server server, Future<void> Function() body) async {
    t.view.physicalSize = const Size(1080, 2000);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    freshPhone();
    entryQueue.items.value = [];
    exitJournal.items.value = [];
    unsentEntries.items.value = [];
    AppConstants.currentUser = 'ayse';
    final prev = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.exceptionAsString().contains('overflowed')) prev?.call(d);
    };
    addTearDown(() => FlutterError.onError = prev);
    await http.runWithClient(() async {
      await ApiClient.saveToken('test-secret-token');
      await t.pumpWidget(MaterialApp(
        navigatorKey: navigatorKey,
        theme: BilParkTheme.light(),
        builder: (_, child) => AttentionHost(child: child!),
        initialRoute: '/saha',
        onGenerateInitialRoutes: (_) => [
          MaterialPageRoute(
              builder: (_) => const MainContainer(
                  streetCode: 'TEVFIK_BEY', streetName: 'Tevfik Bey Caddesi', zoneId: 1, zoneName: 'Bölüm 1'))
        ],
        routes: {'/': (_) => const Scaffold(body: Text('GİRİŞ EKRANI'))},
      ));
      await pumpFor(t, 1000);
      server.log.clear();
      await body();
      await t.pumpWidget(const SizedBox());
      await liveSync.stop();
      entryQueue.stop();
      exitJournal.stop();
      await t.pump(const Duration(seconds: 40));
    }, server.client);
  }

  /// Kartın detayından "Ödemeyi al": geri alma süresi başlar.
  Future<void> pay(WidgetTester t) async {
    t.state<ParkingMapScreenState>(find.byType(ParkingMapScreen, skipOffstage: false)).showSpotDetails(
        t.state<ParkingMapScreenState>(find.byType(ParkingMapScreen, skipOffstage: false)).activeVehicles.first);
    await pumpFor(t, 600);
    expect(find.byType(VehicleDetailScreen), findsOneWidget);
    await t.tap(find.textContaining('Ödemeyi al ·'));
    await pumpFor(t, 600);
    expect(exitJournal.waiting, hasLength(1));
  }

  Future<void> endShift(WidgetTester t) async {
    navigatorKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen(street: 'Tevfik Bey Caddesi')));
    await pumpFor(t, 600);
    await t.tap(find.text('Vardiyayı bitir'));
    await pumpFor(t, 400);
    await t.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Vardiyayı bitir')));
    await pumpFor(t, 300);
  }

  testWidgets('Ölçüt 4: bekleyen ödeme yetkili gider ve sonucu beklenir; vardiya ve token ondan sonra kapanır', (t) async {
    final server = _Server();
    final gate = Completer<http.Response>();
    server.onCheckOut = (_) => gate.future;
    await boot(t, server, () async {
      await pay(t);
      await endShift(t);
      // Ödemenin yanıtı bekleniyor: vardiya kapanmadı, token duruyor
      expect(server.log, ['POST /parking/check-out Bearer test-secret-token']);
      expect(await ApiClient.getToken(), 'test-secret-token');
      expect(find.text('Bekleyen işlemler gönderiliyor…'), findsOneWidget);

      gate.complete(server.ok({'fee': 50, 'paymentMethod': 'CASH'}));
      await pumpFor(t, 1000);
      expect(server.log, ['POST /parking/check-out Bearer test-secret-token', 'POST /auth/logout Bearer test-secret-token']);
      expect(find.text('GİRİŞ EKRANI'), findsOneWidget);
      expect(await ApiClient.getToken(), isNull);
      expect(exitJournal.items.value, isEmpty);
    });
  });

  testWidgets('bağlantı yokken: ne beklediği söylenir; "Bekle" oturumu korur, "Yine de bitir" kaydı telefonda saklar', (t) async {
    final server = _Server();
    await boot(t, server, () async {
      await pay(t);
      server.online = false;
      await entryQueue.enqueue(entryOf('34XYZ99', id: 'r1', user: 'ayse'));
      await endShift(t);
      await pumpFor(t, 1000);
      expect(find.text('Bekleyen işlem var'), findsOneWidget);
      expect(find.text('34 ABC 123 · Ödeme ₺50 Nakit'), findsOneWidget);
      expect(find.text('34 XYZ 99 · Giriş'), findsOneWidget);
      await t.tap(find.text('Bekle'));
      await pumpFor(t, 500);
      expect(await ApiClient.getToken(), 'test-secret-token');
      expect(server.log.where((l) => l.contains('logout')), isEmpty);

      await t.tap(find.text('Vardiyayı bitir'));
      await pumpFor(t, 400);
      await t.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Vardiyayı bitir')));
      await pumpFor(t, 1000);
      await t.tap(find.text('Yine de bitir'));
      await pumpFor(t, 1000);
      expect(find.text('GİRİŞ EKRANI'), findsOneWidget);
      expect(await ApiClient.getToken(), isNull);
      final checkOuts = server.log.where((l) => l.contains('check-out')).length;

      // Oturum kapalıyken hiçbir şey denenmez
      server.log.clear();
      await t.pump(const Duration(minutes: 3));
      expect(server.log, isEmpty);
      expect(checkOuts, 1);

      killProcess();
      final q = EntryQueue(send: (_) async => null);
      final j = ExitJournal();
      await q.load();
      await j.load();
      expect(q.items.value.single.requestId, 'r1');
      expect(j.items.value.single.plate, '34ABC123');
    });
  });

  testWidgets('Ölçüt 5: zaman aşımında mesaj "doğrulanamadı, kontrol ediliyor"; "kaydedilmedi" hiç yazılmaz', (t) async {
    final server = _Server()..onCheckOut = (_) => Completer<http.Response>().future; // yanıt hiç gelmez
    await boot(t, server, () async {
      await pay(t);
      final seen = <String>{};
      for (var i = 0; i < 44; i++) {
        await t.pump(const Duration(milliseconds: 500)); // 5 sn geri alma + 15 sn zaman aşımı
        seen.addAll(t.widgetList<Text>(find.byType(Text, skipOffstage: false)).map((w) => w.data ?? ''));
      }
      expect(seen.where((s) => s.contains('sonucu doğrulanamadı, kontrol ediliyor')), isNotEmpty);
      expect(seen.where((s) => s.contains('kaydedilmedi')), isEmpty);
      // 3 sn sonra sunucuya soruldu: araç hâlâ içeride. Bant her sekmede görünür, ödeme yeniden GÖNDERİLMEDİ
      await pumpFor(t, 4000);
      expect(find.text('Bakmanız gereken 1 kayıt var'), findsOneWidget);
      await t.tap(find.text('Geçmiş'));
      await pumpFor(t, 600);
      expect(find.text('Bakmanız gereken 1 kayıt var'), findsOneWidget);
      expect(server.log.where((l) => l.contains('check-out')), hasLength(1));

      // Görevli banttan listeye gider ve ödemeyi kendisi kaydeder
      server.onCheckOut = (_) async => server.ok({'fee': 50, 'paymentMethod': 'CASH'});
      await t.tap(find.text('Bakmanız gereken 1 kayıt var'));
      await pumpFor(t, 800);
      await t.tap(find.text('Ödemeyi kaydet'));
      await pumpFor(t, 800);
      expect(server.log.where((l) => l.contains('check-out')), hasLength(2));
      expect(exitJournal.items.value, isEmpty);
      expect(find.textContaining('Bekleyen kayıt yok'), findsOneWidget);
    });
  });

  testWidgets('Ölçüt 1: başka caddenin reddedilen girişi her sekmede görünür; onayla kaldırılınca bant kapanır', (t) async {
    final server = _Server();
    await boot(t, server, () async {
      await unsentEntries.add(UnsentEntry(entry: entryOf('06XYZ789', street: 'BASKA', user: 'ayse'), statusCode: 403, message: 'yetki yok'));
      await pumpFor(t, 300);
      expect(find.text('Bakmanız gereken 1 kayıt var'), findsOneWidget);
      await t.tap(find.text('Bakmanız gereken 1 kayıt var'));
      await pumpFor(t, 800);
      expect(find.textContaining('Yöneticinize sorun'), findsOneWidget);
      await t.tap(find.text('Kaldır'));
      await pumpFor(t, 400);
      await t.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Kaldır')));
      await pumpFor(t, 600);
      expect(unsentEntries.items.value, isEmpty);
      await t.tap(find.byTooltip('Geri'));
      await pumpFor(t, 800);
      expect(find.textContaining('Bakmanız gereken'), findsNothing);
    });
  });
}

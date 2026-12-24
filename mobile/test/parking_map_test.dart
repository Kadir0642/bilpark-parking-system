import 'dart:convert';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/live_sync.dart';
import 'package:bilpark/core/theme.dart';
import 'package:bilpark/screens/parking_map_screen.dart';
import 'package:bilpark/widgets/plate_badge.dart';
import 'feed_host.dart';

/// Sahte sunucu: check-in yanıtı ve bağlantı durumu test içinden değiştirilir.
class _Fake {
  bool online = true;
  double debt = 0;
  final List<Map<String, dynamic>> spots = [];
  final List<Map<String, String>> checkIns = [];

  http.Client client() => MockClient((req) async {
        if (!online) throw http.ClientException('bağlantı yok');
        if (req.url.path.endsWith('/parking/check-in')) {
          final q = req.url.queryParameters;
          checkIns.add(q);
          final spot = {
            'id': 100 + checkIns.length,
            'currentPlate': q['plate'],
            'currentType': q['type'],
            'entryTime': DateTime.now().toIso8601String(),
            'side': q['side'],
            'hasSubscription': false,
            'accumulatedDebt': 0.0,
          };
          spots.add(spot); // listede borç rozeti çıkmasın (yalnızca yanıtta borç var)
          return http.Response(jsonEncode({...spot, 'accumulatedDebt': debt}), 200, headers: {'content-type': 'application/json; charset=utf-8'});
        }
        if (req.url.path.endsWith('/parking/filter')) {
          return http.Response(jsonEncode(spots), 200, headers: {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response('{}', 200);
      });
}

Widget _host() => MaterialApp(
      theme: BilParkTheme.light(),
      home: Scaffold(body: FeedHost((f) => ParkingMapScreen(feed: f, streetCode: 'TEVFIK_BEY', streetName: 'Tevfik Bey Caddesi'))),
    );

void _setup(WidgetTester tester, {double w = 720, double h = 1600}) {
  tester.view.physicalSize = Size(w, h);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({});
  ApiClient.resetCache();
  AppConstants.clearAuth();
  entryQueue.items.value = [];
}

Future<void> _pumpFor(WidgetTester tester, [int ms = 600]) async {
  for (var i = 0; i < ms ~/ 50; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Snack'ler ve 30 sn'lik saat bitsin, ekran kapansın (bekleyen zamanlayıcı kalmasın).
Future<void> _teardown(WidgetTester tester) async {
  entryQueue.cancelScheduled();
  await tester.pump(const Duration(seconds: 15));
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
  liveSync.status.value = LiveStatus.connecting;
  entryQueue.cancelScheduled(); // hata sonrası otomatik yeniden deneme zamanlayıcısı kalmasın
  entryQueue.items.value = [];
}

void main() {
  testWidgets('A) bildirim "+" düğmesini örtmez: snack görünürken dokunuş giriş sayfasını açar', (tester) async {
    _setup(tester, w: 720, h: 1600); // 360x800 mantıksal
    final fake = _Fake();
    await http.runWithClient(() async {
      await tester.pumpWidget(_host());
      await _pumpFor(tester);
      final state = tester.state<ParkingMapScreenState>(find.byType(ParkingMapScreen));
      state.checkInVehicle('34ABC123', 'SMALL', 'LEFT');
      await _pumpFor(tester, 400);
      expect(find.text('34ABC123 sokağa eklendi.'), findsOneWidget);

      await tester.tap(find.byTooltip('Elle araç ekle'));
      await _pumpFor(tester, 500);
      expect(find.text('Araç girişi'), findsOneWidget);
      expect(find.text('34ABC123 sokağa eklendi.'), findsOneWidget, reason: 'snack hâlâ görünür olmalı');

      await tester.tapAt(const Offset(180, 20)); // sayfayı kapat
      await _pumpFor(tester, 500);
      await _teardown(tester);
    }, fake.client);
  });

  testWidgets('B) borçlu araç girişinde uyarı çıkar, araç yine eklenir', (tester) async {
    _setup(tester);
    final fake = _Fake()..debt = 120;
    await http.runWithClient(() async {
      await tester.pumpWidget(_host());
      await _pumpFor(tester);
      final state = tester.state<ParkingMapScreenState>(find.byType(ParkingMapScreen));
      state.checkInVehicle('34 abc 123', 'SMALL', 'LEFT');
      await _pumpFor(tester, 900);

      expect(find.text('Borçlu araç'), findsOneWidget);
      expect(find.textContaining('kaçak geçmişi var'), findsOneWidget);
      expect(find.textContaining('₺120'), findsOneWidget);
      expect(fake.checkIns.single['checkInRequestId'], isNotEmpty);

      await tester.tap(find.text('Tamam'));
      await _pumpFor(tester, 500);
      expect(find.text('Borçlu araç'), findsNothing);
      expect(find.byType(PlateBadge), findsOneWidget); // araç listede
      await _teardown(tester);
    }, fake.client);
  });

  testWidgets('B) borç 0 ise uyarı çıkmaz', (tester) async {
    _setup(tester);
    final fake = _Fake()..debt = 0;
    await http.runWithClient(() async {
      await tester.pumpWidget(_host());
      await _pumpFor(tester);
      final state = tester.state<ParkingMapScreenState>(find.byType(ParkingMapScreen));
      state.checkInVehicle('34ABC123', 'SMALL', 'LEFT');
      await _pumpFor(tester, 900);
      expect(find.text('Borçlu araç'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(PlateBadge), findsOneWidget);
      await _teardown(tester);
    }, fake.client);
  });

  testWidgets('C) çevrimdışı giriş "Beklemede" kartı + bant sayacı; bağlantı gelince normal karta döner', (tester) async {
    _setup(tester);
    final fake = _Fake()..online = false;
    await http.runWithClient(() async {
      liveSync.status.value = LiveStatus.offline;
      await tester.pumpWidget(_host());
      await _pumpFor(tester);
      final state = tester.state<ParkingMapScreenState>(find.byType(ParkingMapScreen));
      state.checkInVehicle('34ABC123', 'SMALL', 'RIGHT');
      await _pumpFor(tester, 600);

      expect(entryQueue.items.value.length, 1);
      expect(find.text('Beklemede'), findsOneWidget);
      expect(find.text('1 işlem bekliyor'), findsOneWidget);
      expect(find.textContaining('bağlantı gelince gönderilecek (beklemede)'), findsOneWidget);

      // Bağlantı geldi
      fake.online = true;
      liveSync.status.value = LiveStatus.online;
      entryQueue.flush();
      await _pumpFor(tester, 1000);

      expect(entryQueue.items.value, isEmpty);
      expect(find.text('Beklemede'), findsNothing);
      expect(find.text('1 işlem bekliyor'), findsNothing);
      expect(fake.checkIns.length, greaterThanOrEqualTo(1));
      expect(find.byType(PlateBadge), findsOneWidget);
      await _teardown(tester);
    }, fake.client);
  });

  testWidgets('C) ağ hatasında aynı requestId ile kuyruğa alınır', (tester) async {
    _setup(tester);
    final fake = _Fake()..online = false;
    await http.runWithClient(() async {
      await tester.pumpWidget(_host()); // durum: connecting (çevrimdışı değil) -> önce POST denenir
      await _pumpFor(tester);
      final state = tester.state<ParkingMapScreenState>(find.byType(ParkingMapScreen));
      state.checkInVehicle('34ABC123', 'SMALL', 'LEFT');
      await _pumpFor(tester, 600);
      expect(entryQueue.items.value.length, 1);
      final id = entryQueue.items.value.single.requestId;

      fake.online = true;
      entryQueue.flush();
      await _pumpFor(tester, 800);
      expect(fake.checkIns.single['checkInRequestId'], id);
      expect(entryQueue.items.value, isEmpty);
      await _teardown(tester);
    }, fake.client);
  });

  testWidgets('D) yabancı giriş foreignCountryCode gönderir; TR girişte alan yok; kuyrukta da korunur', (tester) async {
    _setup(tester);
    final fake = _Fake();
    await http.runWithClient(() async {
      await tester.pumpWidget(_host());
      await _pumpFor(tester);
      final state = tester.state<ParkingMapScreenState>(find.byType(ParkingMapScreen));
      state.checkInVehicle('M AB 1234', 'SMALL', 'LEFT', foreign: true, countryCode: 'd');
      await _pumpFor(tester, 600);
      expect(fake.checkIns.last['foreignPlate'], 'true');
      expect(fake.checkIns.last['foreignCountryCode'], 'D');

      state.checkInVehicle('NL1234', 'SMALL', 'LEFT', foreign: true);
      await _pumpFor(tester, 600);
      expect(fake.checkIns.last['foreignPlate'], 'true');
      expect(fake.checkIns.last.containsKey('foreignCountryCode'), isFalse);

      // TR plakasında (kod verilse bile) alan gönderilmez
      state.checkInVehicle('34ABC123', 'SMALL', 'LEFT', countryCode: 'D');
      await _pumpFor(tester, 600);
      expect(fake.checkIns.last.containsKey('foreignCountryCode'), isFalse);
      expect(fake.checkIns.last.containsKey('foreignPlate'), isFalse);

      // Çevrimdışı: kuyruk kodu taşır, kartta şeritte görünür
      fake.online = false;
      liveSync.status.value = LiveStatus.offline;
      state.checkInVehicle('GB 99', 'SMALL', 'RIGHT', foreign: true, countryCode: 'gb');
      await _pumpFor(tester, 600);
      expect(entryQueue.items.value.single.foreignCountryCode, 'GB');
      expect(find.byKey(const Key('plateCountryCode')), findsOneWidget);
      await _teardown(tester);
    }, fake.client);
  });

  testWidgets('E) giriş saati bozuk ya da eksik satır ekranı düşürmez; diğer kartlar ve detay açılır', (tester) async {
    _setup(tester, w: 1080); // test yazı tipi geniştir, dar ekran taşması bu testin konusu değil
    final fake = _Fake();
    fake.spots.addAll([
      {'currentPlate': '34BOZ001', 'currentType': 'SMALL', 'entryTime': null, 'side': 'LEFT'},
      {'currentPlate': '34BOZ002', 'currentType': 'SMALL', 'entryTime': 'dün', 'side': 'RIGHT'},
      {'currentPlate': '34ABC123', 'currentType': 'SMALL', 'entryTime': DateTime.now().toIso8601String(), 'side': 'LEFT'},
    ]);
    await http.runWithClient(() async {
      await tester.pumpWidget(_host());
      await _pumpFor(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(PlateBadge), findsNWidgets(3));
      await tester.tap(find.text('34 BOZ 001'));
      await _pumpFor(tester, 600);
      expect(tester.takeException(), isNull);
      expect(find.text('Araç detayı'), findsOneWidget);
      await _teardown(tester);
    }, fake.client);
  });
}

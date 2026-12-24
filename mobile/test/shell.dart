// Gerçek kabuk (BilParkApp: üst bant, giriş ekranı, MainContainer) sahte sunucuyla.
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/exit_journal.dart';
import 'package:bilpark/core/live_sync.dart';
import 'package:bilpark/core/session_store.dart';
import 'package:bilpark/core/tariff.dart';
import 'package:bilpark/core/unsent_entries.dart';
import 'package:bilpark/core/vehicle_types.dart';
import 'package:bilpark/main.dart';
import 'package:bilpark/screens/parking_map_screen.dart';
import 'durability_support.dart';
import 'fake_backend.dart';
import 'session_support.dart';

/// Zaman geçer; akış canlıysa sunucu 25 sn'de bir yaşam sinyali gönderir.
Future<void> elapse(WidgetTester t, FakeBackend s, Duration d) async {
  for (var i = 0; i < d.inSeconds; i++) {
    await t.pump(const Duration(seconds: 1));
    if (i % 25 == 24) s.heartbeat();
  }
}

Future<void> pumpFor(WidgetTester t, int ms) async {
  for (var i = 0; i < ms ~/ 50; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

ParkingMapScreenState mapOf(WidgetTester t) =>
    t.state<ParkingMapScreenState>(find.byType(ParkingMapScreen, skipOffstage: false));

List<Object?> platesOf(WidgetTester t) => mapOf(t).activeVehicles.map((r) => r['currentPlate']).toList();

/// Telefonda bugün [user] adına açılmış oturum.
Future<void> loggedIn(String user, {Duration tokenLeft = const Duration(hours: 10), DateTime? day}) async {
  await ApiClient.saveToken(fakeToken(user, exp: DateTime.now().add(tokenLeft)));
  await SessionStore.open(SessionRecord(
      user: user, role: 'OFFICER', assignedZoneId: 1, streetCode: 'TEVFIK_BEY', streetName: 'Tevfik Bey Caddesi', //
      zoneId: 1, zoneName: 'Tevfik Bey - Bölüm 1', day: istanbulDay(day ?? DateTime.now())));
}

void forgetMemory() {
  entryQueue.items.value = [];
  exitJournal.items.value = [];
  unsentEntries.items.value = [];
  liveSync.cursor.reset(null);
  liveSync.lastSync.value = null;
  TariffStore.reset();
  VehicleTypeStore.reset();
  ApiClient.resetCache();
  AppConstants.clearAuth();
}

void phoneSize(WidgetTester t) {
  t.view.physicalSize = const Size(1080, 2200);
  t.view.devicePixelRatio = 2.5;
  addTearDown(t.view.reset);
  final prev = FlutterError.onError;
  FlutterError.onError = (d) {
    if (!d.exceptionAsString().contains('overflowed')) prev?.call(d); // test yazı tipi gerçeğinden geniştir
  };
  addTearDown(() => FlutterError.onError = prev);
}

/// Uygulama açılır (main() ile aynı yol).
Future<void> launch(WidgetTester t) async {
  final session = await restoreSession(await SharedPreferences.getInstance());
  await t.pumpWidget(BilParkApp(key: UniqueKey(), session: session));
  await pumpFor(t, 1000);
}

/// Android süreci öldürür: ekran ve bellek gider, diske yazılmış olan kalır.
Future<void> kill(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await liveSync.stop();
  await t.pump(const Duration(seconds: 1));
  await t.runAsync(() async {});
  forgetMemory();
}

Future<void> withShell(WidgetTester t, FakeBackend server, Future<void> Function() body) async {
  phoneSize(t);
  freshPhone();
  await SessionStore.clear();
  forgetMemory();
  await http.runWithClient(() async {
    await body();
    await t.pumpWidget(const SizedBox());
    await liveSync.stop();
    entryQueue.stop();
    exitJournal.stop();
    await t.pump(const Duration(minutes: 1));
  }, server.client);
}

/// Oturumu açık telefonda kabuk hazır; açılış istekleri sayılmış ve silinmiş olarak [body].
Future<void> withOfficer(WidgetTester t, FakeBackend server, Future<void> Function() body) =>
    withShell(t, server, () async {
      await loggedIn('ayse.k');
      await launch(t);
      await elapse(t, server, const Duration(seconds: 5));
      await body();
    });

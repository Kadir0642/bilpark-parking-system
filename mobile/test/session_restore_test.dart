// Uygulama öldürülüp açılınca: aynı gün şifresiz ve internetsiz devam, oturumu gerçekten bitiren durumlar ve ortak
// telefonda "Ben değilim". Gerçek kabuk ve gerçek açılış yolu (restoreSession) kullanılır.
import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/live_sync.dart';
import 'package:bilpark/core/session_store.dart';
import 'package:bilpark/core/tariff.dart';
import 'package:bilpark/screens/auth_screen.dart';
import 'durability_support.dart';
import 'fake_backend.dart';
import 'shell.dart';

Future<Set<String>> _keys() async => (await SharedPreferences.getInstance()).getKeys();

/// Oturumdan telefonda hiçbir şey kalmadı (kuyruk ve günlük ayrı tutulur).
Future<void> _expectNothingLeft() async {
  expect(await _keys(), isNot(anyOf(contains(SessionStore.recordKey), contains(SessionStore.listKey), contains(ApiClient.tokenKey))));
}

void main() {
  testWidgets('aynı gün internetsiz açılış: şifre sorulmaz, son liste saatiyle görünür, giriş kaydedilir, kuyruk durur', (t) async {
    final s = FakeBackend()
      ..enter('34AAA100')
      ..enter('34AAA101', side: 'RIGHT');
    await withOfficer(t, s, () async {
      TariffStore.applyPayload({'id': 1, 'freeMinutes': 5, 'small': {'firstHour': 25, 'extraHour': 15}});
      s.enter('34AAA102');
      await elapse(t, s, const Duration(seconds: 5)); // liste telefona yazılır
      s.online = false;
      s.dropStreams();
      await elapse(t, s, const Duration(seconds: 30));
      expect(liveSync.status.value, LiveStatus.offline);
      unawaited(mapOf(t).checkInVehicle('34QQQ001', 'SMALL', 'LEFT'));
      await pumpFor(t, 500);
      expect(entryQueue.items.value, hasLength(1));

      await kill(t);
      s.requests.clear();
      await launch(t);
      expect(find.byType(AuthScreen), findsNothing);
      expect(AppConstants.currentUser, 'ayse.k');
      expect(platesOf(t), ['34AAA100', '34AAA101', '34AAA102']);
      expect(find.byKey(const ValueKey('staleList')), findsOneWidget);
      expect(TariffStore.current.value?.firstHour('SMALL'), 25);
      expect(entryQueue.items.value.single.plate, '34QQQ001'); // bekleyen kuyruk görünür
      await elapse(t, s, const Duration(seconds: 20));

      // Yeni giriş internetsiz kaydedilir
      unawaited(mapOf(t).checkInVehicle('34QQQ002', 'SMALL', 'LEFT'));
      await pumpFor(t, 500);
      expect(entryQueue.items.value.map((e) => e.plate), ['34QQQ001', '34QQQ002']);
      expect(entryQueue.items.value.map((e) => e.username).toSet(), {'ayse.k'});
      expect(find.byType(AuthScreen), findsNothing);

      // Bağlantı gelir: oturum teyit edilir, liste canlanır, kuyruk aynı kişinin adına gider
      s.online = true;
      await elapse(t, s, const Duration(minutes: 2));
      expect(s.count('GET /me'), greaterThan(0));
      expect(entryQueue.items.value, isEmpty);
      expect(platesOf(t), containsAll(['34QQQ001', '34QQQ002']));
      expect(find.byKey(const ValueKey('staleList')), findsNothing);
      expect(s.requests.where((r) => r.contains('/auth/login')), isEmpty);
    });
  });

  testWidgets('gün değiştiyse giriş ekranı; token, oturum ve plakalar silinir, bekleyen giriş kalır', (t) async {
    final s = FakeBackend()..enter('34AAA100');
    await withOfficer(t, s, () async {
      await elapse(t, s, const Duration(seconds: 5));
      expect(await _keys(), contains(SessionStore.listKey));
      await entryQueue.enqueue(entryOf('34QQQ001', user: 'ayse.k'));
      await kill(t);
      await loggedIn('ayse.k', day: DateTime.now().subtract(const Duration(days: 1))); // oturum dünden kalma
      s.online = false;
      forgetMemory();
      await launch(t);
      expect(find.byType(AuthScreen), findsOneWidget);
      await _expectNothingLeft();
      expect(await onDisk(EntryQueue.prefsKey), contains('34QQQ001'));
    });
  });

  testWidgets('uygulama açıkken gün dönerse öne gelince oturum sakin bir açıklamayla biter', (t) async {
    final s = FakeBackend();
    await withOfficer(t, s, () async {
      await SessionStore.open(SessionRecord(
          user: 'ayse.k', streetCode: 'TEVFIK_BEY', streetName: 'x', day: istanbulDay(DateTime.now().subtract(const Duration(days: 1)))));
      for (final st in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        t.binding.handleAppLifecycleStateChanged(st);
      }
      await pumpFor(t, 1500);
      expect(find.byType(AuthScreen), findsOneWidget);
      expect(find.textContaining('Yeni gün başladı'), findsOneWidget);
      await _expectNothingLeft();
    });
  });

  testWidgets('/me teyitli 401: oturum ve plakalar silinir; 503 ve ağ hatası oturumu bitirmez', (t) async {
    final s = FakeBackend()..enter('34AAA100');
    await withOfficer(t, s, () async {
      await elapse(t, s, const Duration(seconds: 5));
      await kill(t);
      s.meStatus = 503;
      await launch(t);
      await elapse(t, s, const Duration(seconds: 10));
      expect(find.byType(AuthScreen), findsNothing);
      expect(platesOf(t), ['34AAA100']);

      await kill(t);
      s.meStatus = 401;
      await launch(t);
      await elapse(t, s, const Duration(seconds: 6));
      expect(find.byType(AuthScreen), findsOneWidget);
      await _expectNothingLeft();
    });
  });

  testWidgets('pasife alma ve saha değişikliği, uygulama kapalıyken olsa da açılışta uygulanır', (t) async {
    final s = FakeBackend();
    await withOfficer(t, s, () async {
      s.deactivate('ayse.k');
      await pumpFor(t, 1500);
      expect(find.byType(AuthScreen), findsOneWidget);
      await _expectNothingLeft();

      await loggedIn('ayse.k');
      await kill(t);
      s.me = {...s.me, 'zoneId': 2, 'zoneName': 'Bölüm 2'};
      await launch(t);
      await pumpFor(t, 1000);
      expect(find.textContaining('Sahanız değiştirildi: Bölüm 2'), findsOneWidget);
      await t.tap(find.text('Yeniden giriş yap'));
      await elapse(t, s, const Duration(seconds: 2));
      expect(find.byType(AuthScreen), findsOneWidget);
      await _expectNothingLeft();
    });
  });

  testWidgets('ortak telefon: önceki görevlinin adı belirgin; "Ben değilim" tek dokunuşla girişe döner, bekleyen kayıt onun adıyla kalır', (t) async {
    final s = FakeBackend()..enter('34AAA100');
    await withOfficer(t, s, () async {
      await kill(t);
      await launch(t);
      await elapse(t, s, const Duration(seconds: 3));
      expect(find.textContaining('Açık oturum: ayse.k'), findsOneWidget);
      await t.tap(find.text('Cadde')); // şerit her sekmede durur
      await pumpFor(t, 600);
      expect(find.textContaining('Açık oturum: ayse.k'), findsOneWidget);

      await entryQueue.enqueue(entryOf('34QQQ001', user: 'ayse.k'));
      entryQueue.stop(); // henüz gönderilememiş
      s.requests.clear();
      await t.tap(find.text('Ben değilim'));
      await elapse(t, s, const Duration(seconds: 7));
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(AuthScreen), findsOneWidget);
      expect(s.count('POST /auth/logout'), 0); // önceki görevlinin vardiyasını başkası kapatmaz
      await _expectNothingLeft();
      expect(await onDisk(EntryQueue.prefsKey), contains('ayse.k'));

      // Mehmet girer: Ayşe'nin kaydı onun adıyla gönderilmez, kaybolmaz ve onu telaşlandırmaz
      s.requests.clear();
      s.me = {...s.me, 'username': 'mehmet.t'};
      await kill(t);
      await loggedIn('mehmet.t');
      await launch(t);
      await elapse(t, s, const Duration(minutes: 2));
      expect(s.count('POST /parking/check-in'), 0);
      expect(entryQueue.items.value.single.username, 'ayse.k');
      expect(find.textContaining('Bakmanız gereken'), findsNothing);
      expect(find.textContaining('işlem bekliyor'), findsNothing);

      // Ayşe döner: kaydı kendi adına gider
      await kill(t);
      s.me = {...s.me, 'username': 'ayse.k'};
      await loggedIn('ayse.k');
      await launch(t);
      await elapse(t, s, const Duration(minutes: 1));
      expect(s.count('POST /parking/check-in'), 1);
      expect(entryQueue.items.value, isEmpty);
    });
  });

  testWidgets('"Evet, benim" şeridi kapatır; ad ve "Ben değilim" ana sayfada kalır', (t) async {
    await withOfficer(t, FakeBackend(), () async {
      await t.tap(find.text('Evet, benim'));
      await pumpFor(t, 300);
      expect(find.textContaining('Açık oturum'), findsNothing);
      expect(find.textContaining('Görevli: ayse.k'), findsOneWidget);
      expect(find.text('Ben değilim'), findsOneWidget);
    });
  });

  testWidgets('bağlantı yokken "Ben değilim" önce uyarır: yanlış dokunuş görevliyi çalışamaz bırakmaz', (t) async {
    final s = FakeBackend()..online = false;
    await withOfficer(t, s, () async {
      await elapse(t, s, const Duration(seconds: 20));
      await t.tap(find.text('Ben değilim'));
      await pumpFor(t, 500);
      expect(find.text('Şu an bağlantı yok'), findsOneWidget);
      await t.tap(find.text('Vazgeç'));
      await pumpFor(t, 500);
      expect(find.byType(AuthScreen), findsNothing);
      expect(await ApiClient.getToken(), isNotNull);
    });
  });
}

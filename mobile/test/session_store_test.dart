// Oturum kaydı: hangi koşulda sürdürülür, telefona ne yazılır, ne zaman silinir.
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilpark/core/session_store.dart';

import 'session_support.dart';

void main() {
  final now = DateTime.utc(2026, 12, 24, 9); // İstanbul 12:00

  SessionRecord rec({String user = 'ayse.k', String? day}) => SessionRecord(
      user: user,
      role: 'OFFICER',
      assignedZoneId: 1,
      streetCode: 'TEVFIK_BEY',
      streetName: 'Tevfik Bey Caddesi',
      zoneId: 1,
      zoneName: 'Tevfik Bey - Bölüm 1',
      day: day ?? istanbulDay(now));

  Future<SessionRecord?> restore(String? token, {DateTime? at}) async =>
      SessionStore.restore(await SharedPreferences.getInstance(), token: token, now: at ?? now);

  final row = {
    'id': 1, 'version': 3, 'currentPlate': '34ABC123', 'street': 'TEVFIK_BEY', 'side': 'RIGHT', //
    'entryTime': '2026-12-24T10:00:00', 'currentType': 'SMALL', 'status': 'ACTIVE', 'region': 'Merkez',
    'zone': {'id': 1, 'zoneName': 'x', 'leftLandmark': 'y'}, 'accumulatedDebt': 70.0, 'hasSubscription': true,
  };

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SessionStore.clear();
  });

  test('gün Türkiye saatine göredir (telefonun saat dilimine bakılmaz)', () {
    expect(istanbulDay(DateTime.utc(2026, 12, 24, 20, 59)), '2026-12-24');
    expect(istanbulDay(DateTime.utc(2026, 12, 24, 21)), '2026-12-25');
  });

  test('aynı gün, geçerli ve aynı kişiye ait token: oturum bütün alanlarıyla geri gelir', () async {
    await SessionStore.open(rec());
    final r = await restore(fakeToken('ayse.k', exp: now.add(const Duration(hours: 5))));
    expect(r?.toJson(), rec().toJson());
  });

  final later = now.add(const Duration(hours: 5));
  final cases = <String, (String?, DateTime?)>{
    'token yok': (null, null),
    'token süresi dolmuş': (fakeToken('ayse.k', exp: now.subtract(const Duration(minutes: 1))), null),
    'token başka kullanıcının': (fakeToken('mehmet.t', exp: later), null),
    'token okunamıyor': ('abc', null),
    'gün değişmiş': (fakeToken('ayse.k', exp: now.add(const Duration(days: 2))), DateTime.utc(2026, 12, 24, 21, 1)),
  };
  cases.forEach((name, c) {
    test('$name: giriş ekranı; kayıt ve plakalar silinir', () async {
      await SessionStore.open(rec());
      await SessionStore.saveList([row], now);
      expect(await restore(c.$1, at: c.$2), isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), isEmpty);
    });
  });

  test('listeden yalnızca kartı çizmeye yeten alanlar yazılır (borç ve bölge ayrıntısı yazılmaz)', () async {
    await SessionStore.open(rec());
    await SessionStore.saveList([row], now);
    final raw = (await SharedPreferences.getInstance()).getString(SessionStore.listKey)!;
    final saved = (jsonDecode(raw)['rows'] as List).single as Map;
    expect(saved.keys, unorderedEquals(['id', 'currentPlate', 'side', 'entryTime', 'currentType', 'hasSubscription']));

    final back = await SessionStore.loadList();
    expect(back!.asOf.toUtc(), now);
    expect(back.rows.single['zone'], {'id': 1}); // bölge süzgecinden geçsin
    expect(back.rows.single['currentPlate'], '34ABC123');
  });

  test('başka görevlinin listesi okunmaz', () async {
    await SessionStore.open(rec());
    await SessionStore.saveList([row], now);
    await SessionStore.open(rec(user: 'mehmet.t'));
    expect(await SessionStore.loadList(), isNull);
  });

  test('çıkıştan sonra geç kalan yazma plakaları geri getirmez', () async {
    await SessionStore.open(rec());
    final late = SessionStore.saveList([row], now);
    await SessionStore.clear();
    await late;
    await SessionStore.saveList([row], now);
    await SessionStore.saveCatalog(tariff: {'id': 1}, vehicleTypes: null);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
  });
}

// Görevlinin bugünkü vardiya özeti (teslim edilecek nakit dahil). Kaynak sunucudaki toplamdır: GET /me/summary
// (docs/api-ozet-ve-hata.md §1). Uç yoksa (eski sunucu, 404) caddenin son kayıtlarından eski yolla hesaplanır; sunucu
// o listeyi 50 kayıtta kestiği için 50 kayıt geldiyse rakam eksik olabilir ve ekranda söylenir.

import 'api_client.dart';

class ShiftSummary {
  final double collected, cash, pos;
  final int paidCount, runawayCount, subscriptionExits;

  /// Kesilmiş listeden hesaplandı: gerçek rakam daha büyük olabilir.
  final bool maybeIncomplete;

  const ShiftSummary({
    this.collected = 0,
    this.cash = 0,
    this.pos = 0,
    this.paidCount = 0,
    this.runawayCount = 0,
    this.subscriptionExits = 0,
    this.maybeIncomplete = false,
  });

  factory ShiftSummary.fromServer(Map j) {
    double money(String k) => (j[k] as num?)?.toDouble() ?? 0;
    int count(String k) => (j[k] as num?)?.toInt() ?? 0;
    return ShiftSummary(
      collected: money('collected'),
      cash: money('cash'),
      pos: money('pos'),
      paidCount: count('paidCount'),
      runawayCount: count('runawayCount'),
      subscriptionExits: count('subscriptionExits'),
    );
  }

  static const int historyLimit = 50;

  /// Eski sunucu: caddenin son kayıtlarından bu görevlinin bugün kapattıkları.
  factory ShiftSummary.fromHistory(List<dynamic> records, {required int? zoneId, required String? user, required DateTime now}) {
    var collected = 0.0, cash = 0.0, pos = 0.0;
    var paid = 0, runaways = 0, subs = 0;
    for (final r in records) {
      if (r is! Map) continue;
      final z = r['zone'];
      if (zoneId != null && z is Map && z['id'] != zoneId) continue;
      final who = r['collectedByUsername'];
      if (user != null && who is String && who != user) continue;
      final t = DateTime.tryParse('${r['exitTime'] ?? r['entryTime']}')?.toLocal();
      if (t == null || t.year != now.year || t.month != now.month || t.day != now.day) continue;
      final fee = r['fee'] is num ? (r['fee'] as num).toDouble() : 0.0;
      if (r['status'] == 'RUNAWAY') {
        runaways++;
      } else if (r['status'] == 'PAID') {
        paid++;
        collected += fee;
        switch (r['paymentMethod']) {
          case 'CASH':
            cash += fee;
          case 'POS':
            pos += fee;
          case 'SUBSCRIPTION':
            subs++;
        }
      }
    }
    return ShiftSummary(
      collected: collected,
      cash: cash,
      pos: pos,
      paidCount: paid,
      runawayCount: runaways,
      subscriptionExits: subs,
      maybeIncomplete: records.length >= historyLimit,
    );
  }
}

class ShiftSummaryLoader {
  /// 404'ten sonra yeni uç bu süre boyunca sorulmaz (eski sunucuda her özet iki istek olmasın); sunucu oturum
  /// sürerken yenilenirse en geç bu kadar sonra fark edilir.
  static const Duration recheck = Duration(minutes: 10);

  DateTime? _missingSince;

  Future<ShiftSummary> load({required String street, int? zoneId, String? user, bool background = false}) async {
    final missing = _missingSince;
    if (missing == null || DateTime.now().difference(missing) >= recheck) {
      try {
        final data = await ApiClient.get('/me/summary', background: background);
        if (data is Map && data['cash'] is num) {
          _missingSince = null;
          return ShiftSummary.fromServer(data);
        }
      } on ApiException catch (e) {
        if (e.statusCode != 404) rethrow;
      }
      _missingSince = DateTime.now();
    }
    final data = await ApiClient.get('/parking/history', query: {'street': street}, background: background);
    return ShiftSummary.fromHistory(data is List ? data : const [], zoneId: zoneId, user: user, now: DateTime.now());
  }
}

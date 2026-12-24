// Depo kuralları, docs/api-canli-senkron.md §5 sırasıyla. Rastgele yarışlar: spot_store_random_test.dart.
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/spot_store.dart';
import 'package:bilpark/core/sync_event.dart';

SpotRow spot(int id, String plate, {double? debt = 0, bool sub = false, int zone = 1}) => {
      'id': id,
      'currentPlate': plate,
      'side': 'LEFT',
      'entryTime': '2026-12-24T10:00:00',
      'currentType': 'SMALL',
      'zone': {'id': zone},
      'accumulatedDebt': debt,
      'hasSubscription': sub,
    };

SyncEvent ev(int v, String type, Map<String, dynamic> payload) =>
    SyncEvent(version: v, type: 'VEHICLE_$type', scope: 'ZONE', zoneId: 1, payload: payload);
SyncEvent entered(int v, SpotRow s) => ev(v, 'ENTERED', {'plate': s['currentPlate'], 'spotId': s['id'], 'spot': s});
SyncEvent left(int v, int id, String plate, [String type = 'EXITED']) => ev(v, type, {'plate': plate, 'spotId': id});

void main() {
  late SpotStore store;
  late int needed, changes;
  List<Object?> plates() => store.rows.map((r) => r['currentPlate']).toList();

  /// Liste isteği başlayıp hemen dönmüş gibi.
  void list(List<SpotRow> rows, int? v) => store.completeList(store.beginList(), rows, v);

  setUp(() {
    needed = changes = 0;
    store = SpotStore(onChanged: () => changes++, onListNeeded: () => needed++);
    store.cursor.reset(10);
  });

  group('5.2 olaylar', () {
    test('giriş satırı ekler; çıkış, kaçak ve iptal kimlikle siler; hiçbiri liste istemez', () {
      list([spot(1, 'A'), spot(2, 'B'), spot(3, 'C')], 10);
      store.onEvent(entered(11, spot(4, 'D')));
      expect(plates(), ['A', 'B', 'C', 'D']);
      store.onEvent(left(12, 1, 'A'));
      store.onEvent(left(13, 2, 'B', 'RUNAWAY'));
      store.onEvent(left(14, 3, 'C', 'CANCELLED'));
      expect(plates(), ['D']);
      expect(needed, 0);
    });

    test('yinelenen ve eski olay atılır; imleç ilerler', () {
      store.onEvent(entered(12, spot(1, 'A')));
      store.onEvent(left(12, 1, 'A'));
      store.onEvent(left(11, 1, 'A'));
      expect(plates(), ['A']);
      expect(store.cursor.value, 12);
    });

    test('listenin zaten yansıttığı giriş yeniden eklenmez', () {
      list([], 20); // 15'te girip 18'de çıkan araç listede yok
      store.onEvent(entered(15, spot(1, 'A')));
      expect(plates(), isEmpty);
    });

    test('silen olay V\'den eski olsa da uygulanır', () {
      list([], 20);
      store.ownCheckIn(spot(1, 'A')); // geç gelen kendi yanıtımız
      store.onEvent(left(18, 1, 'A'));
      expect(plates(), isEmpty);
    });

    test('kimlik varken plakaya göre silinmez: araç yeniden girmiş olabilir', () {
      list([spot(1, 'A')], 10);
      store.onEvent(entered(12, spot(2, 'A')));
      expect(store.rows.map(SpotStore.idOf), [2]);
      store.onEvent(left(13, 1, 'A'));
      expect(store.rows.map(SpotStore.idOf), [2]);
    });

    test('araç dışı olay listeyi etkilemez ama imleci ilerletir', () {
      store.onEvent(const SyncEvent(version: 11, type: 'TARIFF_UPDATED'));
      expect((changes, needed, store.cursor.value), (0, 0, 11));
    });
  });

  group('5.3 liste', () {
    test('istek uçuştayken gelen olaylar hem ekranda hem yanıtın üstünde uygulanır', () {
      list([spot(1, 'A'), spot(2, 'B')], 10);
      final t = store.beginList();
      store.onEvent(left(11, 1, 'A'));
      store.onEvent(entered(12, spot(3, 'C')));
      expect(plates(), ['B', 'C']); // ekran yanıtı beklemez
      store.completeList(t, [spot(1, 'A'), spot(2, 'B')], 10);
      expect(plates(), ['B', 'C']);
      expect(store.cursor.value, 12); // C listeyle değişmez
    });

    test('ara durum ekrana verilmez: yanıt ve bekleyen olaylar tek değişikliktir', () {
      list([spot(1, 'A')], 10);
      final t = store.beginList();
      store.onEvent(left(11, 1, 'A'));
      final seen = <int>[];
      store.onChanged = () => seen.add(store.rows.length);
      store.completeList(t, [spot(1, 'A'), spot(2, 'B')], 10);
      expect(seen, [1]);
    });

    test('başarısız istek eldeki listeyi bozmaz, sonraki istek eski olayları taşımaz', () {
      list([spot(1, 'A')], 10);
      final t = store.beginList();
      store.onEvent(entered(11, spot(2, 'B')));
      store.failList(t);
      expect(plates(), ['A', 'B']);
      list([spot(1, 'A')], 12); // B 12'de çıkmış
      expect(plates(), ['A']);
    });

    test('değişmeyen satır aynı nesne kalır; hiçbir şey değişmediyse bildirim yok', () {
      list([spot(1, 'A'), spot(2, 'B')], 10);
      final before = store.rows;
      changes = 0;
      list([spot(2, 'B'), spot(1, 'A')], 11); // sıra garanti değil
      expect(changes, 0);
      expect(identical(store.rows, before), isTrue);
      list([spot(1, 'A'), spot(2, 'B', debt: 70)], 12);
      expect(changes, 1);
      expect(identical(store.rows[0], before[0]), isTrue);
      expect(store.rows[1]['accumulatedDebt'], 70);
    });

    test('memur yalnızca kendi bölümünü görür (liste, olay, kendi yanıtı)', () {
      store = SpotStore(accepts: (r) => (r['zone'] as Map)['id'] == 1);
      list([spot(1, 'A'), spot(2, 'B', zone: 2)], 10);
      store.onEvent(entered(11, spot(3, 'C', zone: 2)));
      store.ownCheckIn(spot(4, 'D', zone: 2));
      expect(plates(), ['A']);
    });
  });

  group('5.4 kendi işlemimiz', () {
    test('giriş yanıtı satırı ekler; kendi olayı çift satır açmaz; yeni sunucuda liste istenmez', () {
      list([], 10);
      store.ownCheckIn(spot(1, 'A'));
      store.onEvent(entered(11, spot(1, 'A')));
      expect(plates(), ['A']);
      expect(needed, 0);
    });

    test('çıkış olayı önce, giriş yanıtı sonra gelirse araç dirilmez', () {
      list([], 10);
      store.onEvent(entered(11, spot(1, 'A')));
      store.onEvent(left(12, 1, 'A'));
      store.ownCheckIn(spot(1, 'A'));
      expect(plates(), isEmpty);
    });

    test('plaka yeniden girmişse eski kalışın geç gelen yanıtı yenisini silmez (eski sunucu: çıkış kimliksiz)', () {
      list([], null);
      store.onEvent(ev(12, 'EXITED', {'plate': 'A'})); // 1 numaralı kalış çıktı, kimliği bilinmiyor
      list([spot(2, 'A')], null);
      store.ownCheckIn(spot(1, 'A'));
      expect(store.rows.map(SpotStore.idOf), [2]);
    });

    test('kendi çıkışımız, uçuştaki eski listeyle geri gelmez', () {
      list([spot(1, 'A')], 10);
      final t = store.beginList();
      store.remove(1);
      store.completeList(t, [spot(1, 'A')], 10);
      expect(plates(), isEmpty);
    });
  });

  test('5.5 RESET: uçuştaki yanıt atılır, eski satırlar yeni listeye kadar durur, imleç küçülebilir', () {
    list([spot(1, 'A')], 10);
    store.remove(5);
    final old = store.beginList();
    store.reset(3);
    expect(store.cursor.value, 3);
    expect(store.completeList(old, [spot(9, 'Z')], 10), isFalse);
    expect(plates(), ['A']);
    list([spot(5, 'E')], 3); // veritabanı değişti: kimlik artık başka bir araç olabilir
    expect(plates(), ['E']);
  });

  group('5.6 eski sunucu', () {
    test('spot taşımayan giriş satır uydurmaz, liste ister; bekleyen olaylar yanıta yeniden uygulanır', () {
      list([spot(1, 'A')], null);
      store.onEvent(ev(11, 'ENTERED', {'plate': 'B', 'spotId': 2, 'entryTime': '2026-12-24T10:00:00'}));
      expect(plates(), ['A']);
      expect(needed, 1);
      final t = store.beginList();
      store.onEvent(ev(12, 'EXITED', {'plate': 'A'}));
      store.completeList(t, [spot(1, 'A'), spot(2, 'B')], null);
      expect(plates(), ['B']);
    });

    test('kimliksiz çıkış plakayla siler; listenin zaten yansıttığı eski çıkış yeniden gireni silmez', () {
      list([spot(1, 'A'), spot(2, 'B')], null);
      store.onEvent(ev(11, 'RUNAWAY', {'plate': 'A'}));
      expect(plates(), ['B']);
      list([spot(3, 'A')], 20); // sunucu yenilendi; 15'teki eski biçimli olay hâlâ akışta
      store.onEvent(ev(15, 'EXITED', {'plate': 'A'}));
      expect(plates(), ['A']);
    });

    test('kendi girişinden sonra bugünkü tek liste okuması sürer', () {
      list([], null);
      store.ownCheckIn(spot(1, 'A'));
      expect(plates(), ['A']);
      expect(needed, 1);
    });

    test('borcu bilinmeyen satır eklenir ve liste istenir', () {
      list([], 10);
      store.onEvent(entered(11, spot(1, 'A', debt: null)));
      expect(plates(), ['A']);
      expect(needed, 1);
    });
  });

  test('5.7 iptal edilen kaçak kaydı, içerideki aracın borcu için liste ister; ilgisiz iptal istemez', () {
    SyncEvent cancelled(int v, String plate, String was) => SyncEvent(
        version: v, type: 'RECORD_CANCELLED', payload: {'recordId': 1, 'plate': plate, 'previousStatus': was, 'fee': 70});
    list([spot(1, 'A', debt: 70)], 10);
    store.onEvent(cancelled(11, 'A', 'PAID'));
    store.onEvent(cancelled(12, 'Z', 'RUNAWAY'));
    expect(needed, 0);
    store.onEvent(cancelled(13, 'A', 'RUNAWAY'));
    expect(needed, 1);
    expect(plates(), ['A']); // listeden araç çıkarmaz
  });

  test('telefondaki son liste yalnızca boş depoya konur', () {
    store.seed([spot(1, 'A')]);
    store.seed([spot(2, 'B')]);
    expect(plates(), ['A']);
    list([spot(3, 'C')], 10);
    expect(plates(), ['C']);
  });
}

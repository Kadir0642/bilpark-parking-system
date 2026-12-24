// Depo ile sahte sunucunun rastgele yarıştırılması. Her tohum ayrı bir senaryodur: girişler, çıkışlar, iptaller, aynı
// plakanın yeniden girişi, geciken ve başarısız olan liste yanıtları, geciken kendi yanıtlarımız, yinelenen olaylar,
// kopan akış, RESET (veritabanı geri alınmış olabilir) ve oturum sürerken yenilenen/geri alınan sunucu.
//
// İki şey denetlenir: her adımda "çıkmış araç dirilmez, içerideki araç kaybolmaz"; sonunda depo = sunucu.
// Kırmızı olursa çıktıdaki tohumla tek senaryo koşulur:  flutter test test/spot_store_random_test.dart
//   --dart-define=SPOT_SEED=<tohum> --dart-define=SPOT_MODE=<yeni|eski|karisik>
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/spot_store.dart';
import 'package:bilpark/core/sync_event.dart';

const _seed = int.fromEnvironment('SPOT_SEED', defaultValue: -1);
const _mode = String.fromEnvironment('SPOT_MODE');
const _runs = int.fromEnvironment('SPOT_RUNS', defaultValue: 3000);

enum ServerKind { yeni, eski, karisik }

class _Car {
  final int id;
  final String plate;
  final int enteredAt; // olay sürümü
  int? leftAt;
  _Car(this.id, this.plate, this.enteredAt);
}

/// Sunucunun gerçeği. Tek bölge; başka bölgenin olayları sürümü artırır ama görünmez.
class _Server {
  final Random rng;
  bool modern;
  _Server(this.rng, this.modern);

  int version = 0;
  int nextId = 100;
  final Map<int, _Car> inside = {};
  final Map<int, _Car> all = {};
  final List<SyncEvent> log = [];

  SpotRow row(_Car c) => {
        'id': c.id,
        'currentPlate': c.plate,
        'side': c.id.isEven ? 'LEFT' : 'RIGHT',
        'entryTime': '2026-12-24T10:00:00',
        'currentType': 'SMALL',
        'zone': {'id': 1},
        'accumulatedDebt': 0.0,
        'hasSubscription': false,
      };

  void _publish(String type, Map<String, dynamic> payload) {
    version += 1 + rng.nextInt(3); // sürümler ardışık değildir
    log.add(SyncEvent(version: version, type: type, scope: 'ZONE', zoneId: 1, payload: payload));
  }

  _Car enter(String plate) {
    final id = nextId++;
    _publish('VEHICLE_ENTERED', {'plate': plate, 'spotId': id});
    final c = _Car(id, plate, version);
    if (modern) log.last.payload['spot'] = row(c);
    inside[id] = all[id] = c;
    return c;
  }

  void leave(_Car c) {
    inside.remove(c.id);
    final type = const ['VEHICLE_EXITED', 'VEHICLE_RUNAWAY', 'VEHICLE_CANCELLED'][rng.nextInt(3)];
    _publish(type, {'plate': c.plate, 'recordId': 9000 + c.id, if (modern) 'spotId': c.id});
    c.leftAt = version;
  }

  /// Veritabanı eski bir hâline döner: sürüm küçülür, sonradan girenler hiç olmamış sayılır.
  void restore() {
    final back = (version * rng.nextDouble()).floor();
    version = back;
    log.removeWhere((e) => e.version > back);
    for (final c in all.values.toList()) {
      if (c.enteredAt > back) {
        all.remove(c.id);
        inside.remove(c.id);
      } else if ((c.leftAt ?? 0) > back) {
        c.leftAt = null;
        inside[c.id] = c;
      }
    }
    // Aynı plaka iki kez içeride kalamaz
    final seen = <String>{};
    for (final c in inside.values.toList().reversed) {
      if (!seen.add(c.plate)) inside.remove(c.id);
    }
  }
}

class _ListCall {
  final int ticket;
  List<SpotRow>? rows; // sunucunun okuduğu an doldurulur
  int? version;
  _ListCall(this.ticket);
}

class _OwnEntry {
  final SpotRow row;
  final int epoch;
  _OwnEntry(this.row, this.epoch);
}

class _World {
  final int seed;
  final ServerKind kind;
  final Random rng;
  late final _Server server = _Server(rng, kind != ServerKind.eski);
  late final SpotStore store = SpotStore(onListNeeded: () => wanted = true);

  bool wanted = true;
  bool connected = true;
  final List<SyncEvent> wire = []; // akışta yolda olan olaylar
  int sent = 0; // akışa konmuş son sürüm
  final List<_ListCall> lists = []; // RESET'ten sonra eskisi uçarken yenisi başlayabilir
  final List<_OwnEntry> entries = [];
  final List<int> exits = [];
  int epoch = 0;
  bool loaded = false; // son RESET'ten beri en az bir liste geldi mi
  final Set<int> gone = {}; // çıkış yanıtını aldığımız araçlar (olayı henüz gelmemiş olabilir)
  final List<String> trace = [];

  _World(this.seed, this.kind) : rng = Random(seed);

  String get _plate => '34AA${100 + rng.nextInt(9)}'; // az plaka: yeniden giriş sık olsun

  void run() {
    for (var i = rng.nextInt(4); i > 0; i--) {
      _enterSomeone();
    }
    store.cursor.reset(server.version); // GET /sync
    sent = server.version;
    for (var i = 0; i < 90; i++) {
      _step();
      _check();
    }
    _drain();
  }

  void _say(String s) => trace.add('${trace.length}. $s  [C=${store.cursor.value} V=${store.listVersion}]');

  _Car? _enterSomeone() {
    final p = _plate;
    if (server.inside.values.any((c) => c.plate == p)) return null;
    return server.enter(p);
  }

  _Car? _someInside() =>
      server.inside.isEmpty ? null : server.inside.values.elementAt(rng.nextInt(server.inside.length));

  void _step() {
    if (kind == ServerKind.karisik && rng.nextInt(25) == 0) {
      server.modern = !server.modern;
      connected = false; // sunucu yeniden başladı
      wire.clear();
      _say(server.modern ? 'sunucu yenilendi' : 'sunucu geri alındı');
    }
    switch (rng.nextInt(100)) {
      case < 16:
        final c = _enterSomeone();
        if (c != null) _say('başkası girdi ${c.plate}#${c.id} v${server.version}');
      case < 27:
        final c = _someInside();
        if (c != null) {
          server.leave(c);
          _say('başkası çıkardı ${c.plate}#${c.id} v${server.version}');
        }
      case < 34:
        final c = _enterSomeone();
        if (c != null) {
          entries.add(_OwnEntry(server.row(c), epoch));
          _say('kendi girişimiz ${c.plate}#${c.id} v${server.version} (yanıt yolda)');
        }
      case < 39:
        // Yalnızca ekranda görünen araca işlem yapılabilir
        final mine = store.rows.map(SpotStore.idOf).where(server.inside.containsKey).toList();
        if (mine.isNotEmpty) {
          final c = server.inside[mine[rng.nextInt(mine.length)]]!;
          server.leave(c);
          exits.add(c.id);
          _say('kendi çıkışımız ${c.plate}#${c.id} v${server.version} (yanıt yolda)');
        }
      case < 47:
        if (entries.isNotEmpty) _ownEntryArrives();
      case < 52:
        if (exits.isNotEmpty) {
          final id = exits.removeAt(0);
          store.remove(id);
          gone.add(id);
          _say('çıkış yanıtı geldi #$id');
        }
      case < 74:
        _pump();
        for (var n = 1 + rng.nextInt(3); n > 0 && wire.isNotEmpty; n--) {
          _deliver(wire.removeAt(0));
        }
      case < 77:
        // Aynı olay bir daha (ör. /sync yanıtı ile akış çakıştı)
        final seen = server.log.where((e) => e.version <= (store.cursor.value ?? 0)).toList();
        if (seen.isNotEmpty) _deliver(seen[rng.nextInt(seen.length)]);
      case < 80:
        connected = !connected;
        if (!connected) wire.clear(); // yoldaki kareler kaybolur
        _say(connected ? 'akış yeniden bağlandı' : 'akış koptu');
      case < 82:
        _reset();
      case < 90:
        if (rng.nextInt(12) == 0) wanted = true; // elle yenileme / 10 dk uzlaştırması
        _startList();
      case < 95:
        _serverReadsList();
      default:
        _listArrives(fail: rng.nextInt(8) == 0);
    }
  }

  void _ownEntryArrives() {
    final e = entries.removeAt(rng.nextInt(entries.length));
    final id = SpotStore.idOf(e.row)!;
    // RESET'ten önce atılmış isteğin yanıtı satır olarak kullanılmaz: arada kaçan çıkışı bilemeyiz, liste doğrular
    // (street_feed.dart de böyle yapar)
    if (e.epoch == epoch) {
      store.ownCheckIn(e.row);
    } else {
      wanted = true;
    }
    _say('giriş yanıtı geldi #$id');
  }

  void _pump() {
    if (!connected) return;
    final from = max(sent, store.cursor.value ?? 0);
    if (wire.isEmpty) sent = store.cursor.value ?? 0; // since=C ile oynatma
    final start = wire.isEmpty ? sent : from;
    for (final e in server.log) {
      if (e.version > start) wire.add(e);
    }
    if (wire.isNotEmpty) sent = max(sent, wire.last.version);
  }

  void _deliver(SyncEvent e) {
    store.onEvent(e);
    _say('olay v${e.version} ${e.type} ${e.payload['plate']}#${e.payload['spotId']}');
  }

  void _reset() {
    if (rng.nextInt(3) == 0) server.restore();
    epoch++;
    loaded = false;
    wire.clear();
    gone.clear(); // veritabanı geri alındıysa çıkış hiç olmamış olabilir
    exits.clear(); // yanıtı RESET'i aşan çıkış: liste zaten sonrasını okur
    store.reset(server.version);
    sent = server.version;
    wanted = true;
    _say('RESET');
  }

  void _startList() {
    if (!wanted || store.listInFlight) return;
    wanted = false;
    lists.add(_ListCall(store.beginList()));
    _say('liste istendi');
  }

  void _serverReadsList() {
    final l = lists.where((x) => x.rows == null).firstOrNull;
    if (l == null) return;
    l.rows = [for (final c in server.inside.values) server.row(c)]..shuffle(rng);
    l.version = server.modern ? server.version : null;
    _say('sunucu listeyi okudu v${l.version} (${l.rows!.length} araç)');
  }

  void _listArrives({required bool fail}) {
    final ready = lists.where((x) => x.rows != null).toList();
    if (ready.isEmpty) return;
    final l = ready[rng.nextInt(ready.length)];
    lists.remove(l);
    if (fail) {
      final mine = store.listInFlight && lists.every((x) => x.ticket < l.ticket);
      store.failList(l.ticket);
      if (mine) wanted = true; // beklemeyle yeniden denenir
      _say('liste başarısız');
      return;
    }
    if (store.completeList(l.ticket, l.rows!, l.version)) {
      loaded = true;
      }
    _say('liste geldi v${l.version}');
  }

  /// Ara durum: yeni sunucuda, liste bir kez geldikten sonra her an doğru olmalı.
  void _check() {
    if (kind != ServerKind.yeni || !loaded) return;
    final c = store.cursor.value ?? 0;
    final shown = store.rows.map((r) => SpotStore.idOf(r)!).toSet();
    for (final car in server.all.values) {
      if (car.leftAt != null && car.leftAt! <= c && shown.contains(car.id)) {
        _bad('çıkmış araç listede: ${car.plate}#${car.id} (çıkış v${car.leftAt})');
      }
      if (car.leftAt == null && car.enteredAt <= c && !shown.contains(car.id)) {
        _bad('içerideki araç listede yok: ${car.plate}#${car.id} (giriş v${car.enteredAt})');
      }
    }
    final back = shown.intersection(gone);
    if (back.isNotEmpty) _bad('kendi çıkardığımız araç geri geldi: $back');
    final plates = store.rows.map((r) => r['currentPlate']).toList();
    if (plates.toSet().length != plates.length) _bad('aynı plaka iki kez listede');
  }

  /// Her şey yerine ulaşır; depo sunucuya eşit olmalı.
  void _drain() {
    connected = true;
    for (var round = 0; round < 50; round++) {
      while (entries.isNotEmpty) {
        _ownEntryArrives();
      }
      while (exits.isNotEmpty) {
        store.remove(exits.removeAt(0));
      }
      _pump();
      while (wire.isNotEmpty) {
        _deliver(wire.removeAt(0));
      }
      _startList();
      if (lists.isEmpty) break;
      while (lists.isNotEmpty) {
        _serverReadsList();
        _listArrives(fail: false);
      }
    }
    if (wanted || lists.isNotEmpty) _bad('liste isteği hiç durulmadı');
    final shown = {for (final r in store.rows) SpotStore.idOf(r)!: r['currentPlate']};
    final truth = {for (final c in server.inside.values) c.id: c.plate};
    if (shown.length != truth.length || truth.entries.any((e) => shown[e.key] != e.value)) {
      _bad('depo sunucuya eşit değil\n  depo:   $shown\n  sunucu: $truth');
    }
  }

  Never _bad(String why) => fail('TOHUM $seed, sunucu ${kind.name}: $why\n${trace.join('\n')}');
}

void main() {
  for (final kind in ServerKind.values) {
    if (_mode.isNotEmpty && _mode != kind.name) continue;
    test('rastgele ${_seed >= 0 ? 'tohum $_seed' : '$_runs senaryo'}: depo ${kind.name} sunucuya yakınsar', () {
      if (_seed >= 0) return _World(_seed, kind).run();
      for (var s = 0; s < _runs; s++) {
        _World(s, kind).run();
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}

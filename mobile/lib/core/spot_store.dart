// İçerideki araçların TEK listesi. Olaylar, liste yanıtları ve görevlinin kendi işlemleri burada birleşir; ekranlar
// yalnızca buradan okur. docs/api-canli-senkron.md §5'in birebir karşılığıdır (C, V, rows, removed, buffer).
//
// Saf Dart: ağ, zamanlayıcı ve arayüz yoktur. İstek atmaz, "liste gerekli" der ([onListNeeded]); isteği ne zaman ve
// nasıl atacağına street_feed.dart karar verir. Bu yüzden rastgele sıralı binlerce senaryoyla sınanabilir.

import 'sync_event.dart';

/// `/parking/filter` satırı. Satırlar değiştirilmez: içerik değişirse yeni nesne gelir, aynı nesne "değişmedi" demektir.
typedef SpotRow = Map<String, dynamic>;

class SpotStore {
  /// `C`. Taşıma katmanı (LiveSync) aynı nesneyi ilerletir.
  final SyncCursor cursor;

  /// Bu ekranın satırı mı (memur kendi bölümünü görür)?
  final bool Function(SpotRow row) _accepts;

  void Function()? onChanged;

  /// Olay tek başına yetmedi: çağıran listeyi (birleştirerek) yeniden ister.
  void Function()? onListNeeded;

  SpotStore({SyncCursor? cursor, bool Function(SpotRow row)? accepts, this.onChanged, this.onListNeeded})
      : cursor = cursor ?? SyncCursor(),
        _accepts = accepts ?? ((_) => true);

  static const vehicleEvents = {
    'VEHICLE_ENTERED', 'VEHICLE_EXITED', 'VEHICLE_RUNAWAY', 'VEHICLE_CANCELLED', 'RECORD_CANCELLED', //
  };

  Map<Object, SpotRow> _rows = {};
  int _listVersion = 0; // V
  final Set<int> _removed = {};
  final List<SyncEvent> _buffer = [];
  int? _inFlight; // uçuştaki liste isteğinin bileti
  int _ticket = 0;
  List<SpotRow>? _sorted;

  int get listVersion => _listVersion;
  bool get listInFlight => _inFlight != null;

  /// Kimlik sırasıyla (geliş sırası); sunucunun satır sırası garanti değildir. Değişmediyse aynı liste nesnesi döner.
  List<SpotRow> get rows => _sorted ??= List.unmodifiable(_rows.values.toList()..sort(_byId));

  static int _byId(SpotRow a, SpotRow b) => (idOf(a) ?? _last).compareTo(idOf(b) ?? _last);
  static const int _last = 1 << 52;

  static int? idOf(SpotRow row) => (row['id'] as num?)?.toInt();

  // Sunucu her satırda id verir; yine de id'siz bir satır listeyi düşürmesin diye plakayla tutulur.
  static Object _keyOf(SpotRow row) => idOf(row) ?? '${row['currentPlate']}';

  // --- 5.2 Olaylar ---

  /// Sıra denetimiyle birlikte (yinelenen ve eski olay atılır).
  void onEvent(SyncEvent e) {
    if (cursor.advance(e.version)) receive(e);
  }

  /// Sırası [cursor] ile zaten denetlenmiş olay.
  void receive(SyncEvent e) {
    if (!vehicleEvents.contains(e.type)) return;
    if (listInFlight) _buffer.add(e);
    _apply(e);
  }

  void _apply(SyncEvent e) {
    final p = e.payload;
    switch (e.type) {
      case 'VEHICLE_ENTERED':
        final spot = p['spot'];
        if (spot is! Map) {
          onListNeeded?.call();
          return;
        }
        if (e.version <= _listVersion) return; // liste zaten yansıtıyor
        upsert(Map<String, dynamic>.from(spot));
        if (spot['accumulatedDebt'] == null) onListNeeded?.call();
      case 'VEHICLE_EXITED' || 'VEHICLE_RUNAWAY' || 'VEHICLE_CANCELLED':
        final id = p['spotId'];
        if (id is num) {
          remove(id.toInt()); // V'ye bakılmaz: kimlik yeniden kullanılmaz, silmek her zaman doğrudur
        } else if (e.version > _listVersion) {
          _removeWhere((r) => r['currentPlate'] == p['plate']); // eski olay
        }
      case 'RECORD_CANCELLED':
        // Kapanmış kaçak iptal edildi: içerideki aracın eski borcu değişmiş olabilir (5.7)
        if (e.version > _listVersion &&
            p['previousStatus'] == 'RUNAWAY' &&
            _rows.values.any((r) => r['currentPlate'] == p['plate'])) {
          onListNeeded?.call();
        }
    }
  }

  // --- 5.2 / 5.4 Tek satır: olaydan ya da kendi giriş/çıkış yanıtından ---

  void upsert(SpotRow spot) {
    final id = idOf(spot);
    if (id != null && _removed.contains(id)) return; // geç gelen yanıt çıkmış aracı diriltmesin
    if (!_accepts(spot)) return;
    final key = _keyOf(spot);
    final old = _rows[key];
    if (old != null && _same(old, spot)) return;
    // Aynı plakanın daha büyük kimlikli satırı varsa plaka yeniden girmiştir; geç gelen bu satır eskidir
    if (id != null && _rows.values.any((r) => r['currentPlate'] == spot['currentPlate'] && (idOf(r) ?? 0) > id)) return;
    _rows.removeWhere((k, r) => k != key && r['currentPlate'] == spot['currentPlate']);
    _rows[key] = spot;
    _changed();
  }

  /// Kendi girişimizin yanıtı (5.4). RESET'ten önce atılmış isteğin yanıtı buraya VERİLMEZ (arada kaçan çıkış
  /// bilinemez); çağıran onun yerine liste ister. Normalde liste istenmez; yalnızca sürümsüz (eski) sunucuda bugünkü tek okuma sürer, çünkü
  /// orada çıkış olayı kimlik taşımaz ve geç gelen bu yanıtın dirilttiği araç ayırt edilemez.
  void ownCheckIn(SpotRow spot) {
    upsert(spot);
    if (_listVersion == 0) onListNeeded?.call();
  }

  void remove(int id) {
    _removed.add(id);
    if (_rows.remove(id) != null) _changed();
  }

  void _removeWhere(bool Function(SpotRow) test) {
    final before = _rows.length;
    _rows.removeWhere((_, r) => test(r));
    if (_rows.length != before) _changed();
  }

  // --- 5.3 Liste ---

  /// İstekten ÖNCE çağrılır. Dönen bilet [completeList] / [failList] ile kapatılır; yeni bilet eskisini geçersiz kılar.
  int beginList() {
    _buffer.clear();
    return _inFlight = ++_ticket;
  }

  /// [version]: `X-Sync-Version`; başlık yoksa null (eski sunucu). false: bilet geçersiz (RESET), yanıt atıldı.
  bool completeList(int ticket, Iterable<SpotRow> list, int? version) {
    if (_inFlight != ticket) return false;
    _inFlight = null;
    _listVersion = version ?? 0;
    final next = <Object, SpotRow>{};
    for (final r in list) {
      if (_removed.contains(idOf(r)) || !_accepts(r)) continue;
      final key = _keyOf(r);
      final old = _rows[key];
      next[key] = old != null && _same(old, r) ? old : r; // değişmeyen satır aynı nesne kalır: kartı yeniden çizilmez
    }
    final same = next.length == _rows.length && next.entries.every((e) => identical(_rows[e.key], e.value));
    _rows = next;
    final waiting = List.of(_buffer);
    _buffer.clear();
    _held = true; // ekran, olayları henüz uygulanmamış ara durumu görmesin
    _pending = false;
    if (!same) _changed();
    waiting.forEach(_apply);
    _held = false;
    if (_pending) onChanged?.call();
    return true;
  }

  /// Liste alınamadı: eldeki satırlar durur ve olaylarla güncellenmeyi sürdürür.
  void failList(int ticket) {
    if (_inFlight != ticket) return;
    _inFlight = null;
    _buffer.clear();
  }

  // --- 5.5 RESET ve ilk dolum ---

  /// Arada kaçan olaylar bilinmiyor. Eldeki satırlar yeni liste gelene kadar ekranda kalır; uçuştaki yanıt atılır.
  /// [version] verilirse imleç de ona çekilir (taşıma zaten çektiyse verilmez).
  void reset([int? version]) {
    if (version != null) cursor.reset(version);
    _removed.clear();
    _buffer.clear();
    _listVersion = 0;
    _inFlight = null;
  }

  /// Telefonda saklanan son liste (yalnızca liste henüz boşken).
  void seed(Iterable<SpotRow> list) {
    if (_rows.isNotEmpty) return;
    for (final r in list) {
      if (_accepts(r)) _rows[_keyOf(r)] = r;
    }
    if (_rows.isNotEmpty) _changed();
  }

  bool _held = false, _pending = false;

  void _changed() {
    _sorted = null;
    if (_held) {
      _pending = true;
    } else {
      onChanged?.call();
    }
  }

  /// JSON değerleri için derin eşitlik.
  static bool _same(Object? a, Object? b) {
    if (a is Map && b is Map) {
      return a.length == b.length && a.keys.every((k) => b.containsKey(k) && _same(a[k], b[k]));
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_same(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }
}

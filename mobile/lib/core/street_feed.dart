// Açık sahanın araç listesini depoya (spot_store.dart) taşıyan katman: listeyi NE ZAMAN isteyeceğine karar verir,
// başarısız isteği bekleyip yineler, seyrek uzlaştırmayı yapar ve son listeyi telefona yazdırır.
// GET /parking/filter yalnızca buradan çağrılır. Sözleşme: docs/api-canli-senkron.md §5.3-5.7.
//
// Liste yalnızca şu durumlarda istenir: başlangıç ve RESET; olay tek başına yetmediğinde (eski sunucu, eksik yük);
// liste ekrandayken 10 dakikadan eskiyse; görevli elle yenilediğinde. Giriş, çıkış, sekme değişimi istek doğurmaz.

import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'api_client.dart';
import 'backoff.dart';
import 'refresh_coalescer.dart';
import 'session_store.dart';
import 'spot_store.dart';
import 'sync_event.dart';

/// Liste yanıtı; [version] `X-Sync-Version` (yoksa null: eski sunucu).
typedef SpotListResponse = ({List<dynamic> rows, int? version});

Future<SpotListResponse> _fetchFromApi(String street, {required bool background}) async {
  int? version;
  final data = await ApiClient.get('/parking/filter',
      query: {'street': street},
      background: background,
      onHeaders: (h) => version = int.tryParse(h['x-sync-version'] ?? ''));
  return (rows: data is List ? data : const [], version: version);
}

class StreetFeed {
  final String street;
  final int? zoneId;
  final Future<SpotListResponse> Function(String street, {required bool background}) _fetch;
  final DateTime Function() _now;
  final Random _rng;

  /// Akıştan son haber alınan an; saklanan listenin "şu saatteki hâli" bilgisi için.
  final DateTime? Function()? lastSync;

  /// Olayı olmayan değişiklikler (abonelik, başka bölgedeki borç) için sigorta (§5.7).
  static const Duration reconcileAfter = Duration(minutes: 10);

  /// Aynı anda başlayan telefonlar aynı anda uzlaştırmasın.
  static const Duration _reconcileJitter = Duration(minutes: 1);
  static const Duration _saveDelay = Duration(seconds: 3);

  late final SpotStore store;
  late final RefreshCoalescer _gate = RefreshCoalescer(action: _run, canRun: () => _visible);
  final SingleFlight<void> _flight = SingleFlight();
  final ValueNotifier<List<SpotRow>> _rows = ValueNotifier(const []);

  /// Telefonda saklanan liste gösteriliyorsa doğru olduğu an; sunucudan ilk liste gelince null.
  final ValueNotifier<DateTime?> _restoredAsOf = ValueNotifier(null);

  /// Sunucudan ya da telefondan bir liste bilindi mi? false iken boş liste "sokak boş" demek değildir.
  final ValueNotifier<bool> _known = ValueNotifier(false);

  bool _visible = false;
  bool _disposed = false;
  DateTime? _lastListAt;
  DateTime? _epochAt; // son başlangıç ya da RESET
  int _failures = 0;
  Timer? _reconcile;
  Timer? _save;

  StreetFeed({
    required this.street,
    this.zoneId,
    SyncCursor? cursor,
    Future<SpotListResponse> Function(String street, {required bool background})? fetch,
    DateTime Function()? now,
    Random? rng,
    this.lastSync,
  })  : _fetch = fetch ?? _fetchFromApi,
        _now = now ?? DateTime.now,
        _rng = rng ?? Random() {
    store = SpotStore(cursor: cursor, accepts: _accepts, onChanged: _changed, onListNeeded: requestList);
  }

  ValueListenable<List<SpotRow>> get rows => _rows;
  ValueListenable<DateTime?> get restoredAsOf => _restoredAsOf;
  ValueListenable<bool> get known => _known;

  // Memur yalnızca kendi bölümünü görür. Bu kural yalnızca buradadır.
  bool _accepts(SpotRow r) {
    final z = r['zone'];
    return zoneId != null ? z is Map && z['id'] == zoneId : r['street'] == null || r['street'] == street;
  }

  bool isMine(SyncEvent e) {
    if (e.zoneId != null && zoneId != null) return e.zoneId == zoneId;
    return e.street == null || e.street == street;
  }

  // --- Olaylar ve kendi işlemlerimiz (ağ yok) ---

  /// Sırası taşıma katmanında denetlenmiş olay.
  void onEvent(SyncEvent e) {
    if (isMine(e)) store.receive(e);
  }

  /// Kendi girişimizin yanıtı. [sentAt]: isteğin gönderildiği an.
  void checkedIn(Object? body, {required DateTime sentAt}) {
    if (body is! Map) return;
    final epoch = _epochAt;
    if (epoch != null && sentAt.isBefore(epoch)) {
      requestList(); // araya RESET girdi: bu satırın çıkışını kaçırmış olabiliriz
    } else {
      store.ownCheckIn(Map<String, dynamic>.from(body));
    }
  }

  /// Kendi çıkış, kaçak ya da iptal işlemimiz kesinleşti.
  void left(int? spotId) {
    if (spotId != null) store.remove(spotId);
  }

  // --- Liste ---

  /// Oturum başladı (ilk `/sync` alındı) ya da RESET geldi: bilinenler sıfırlanır, liste baştan alınır.
  void resync() {
    _epochAt = _now();
    final inFlight = store.listInFlight;
    store.reset();
    if (!inFlight) _gate.request(now: true); // uçuştaki istek yanıtını atıp yenisini kendisi ister
  }

  /// Art arda gelen istekler tek okumada birleşir; liste ekranda değilse ekrana dönülünce yapılır.
  void requestList() => _gate.request();

  /// Görevli elle yeniledi. Hata döner.
  Future<ApiException?> refresh() async {
    try {
      await _flight.run(() => _once(background: false));
      return null;
    } on ApiException catch (e) {
      return e;
    }
  }

  /// Bağlantı döndü: ağ hatası yüzünden bekleyen okuma varsa hemen denenir (sunucu yoğunsa beklemeye uyulur).
  void onOnline() {
    if (_failures > 0 && !_lastBusy) _gate.retryNow();
  }

  bool _lastBusy = false;

  Future<void> _run() async {
    try {
      await _flight.run(() => _once(background: true));
    } on ApiException catch (e) {
      if (e.isUnauthorized) return; // giriş ekranına dönülüyor
      RefreshDeferred.throwIfBusy(e);
      throw RefreshDeferred(backoffDelay(_failures, base: const Duration(seconds: 5), cap: const Duration(minutes: 2), rng: _rng));
    }
  }

  Future<void> _once({required bool background}) async {
    if (_disposed) return;
    final ticket = store.beginList();
    try {
      final r = await _fetch(street, background: background);
      if (_disposed) return;
      final ok = store.completeList(ticket, r.rows.whereType<Map>().map(Map<String, dynamic>.from), r.version);
      if (!ok) return _once(background: background); // RESET araya girdi: yanıt atıldı
      _failures = 0;
      _lastBusy = false;
      _lastListAt = _now();
      _restoredAsOf.value = null;
      _known.value = true;
      _armReconcile();
      _scheduleSave();
    } on ApiException catch (e) {
      _failures++;
      _lastBusy = e.isBusy;
      if (!background && !store.listInFlight) requestList(); // RESET araya girdi ve elle yenileme başarısız oldu
      rethrow;
    } finally {
      store.failList(ticket); // tamamlandıysa etkisiz
    }
  }

  /// Liste şu an görevlinin önünde mi (uygulama önde ve Ana sayfa ya da Cadde açık)?
  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    _gate.resume();
    _armReconcile();
  }

  void _armReconcile() {
    _reconcile?.cancel();
    _reconcile = null;
    final last = _lastListAt;
    if (_disposed || !_visible || last == null) return;
    final left = last.add(reconcileAfter + randomJitter(_reconcileJitter, _rng)).difference(_now());
    _reconcile = Timer(left.isNegative ? Duration.zero : left, requestList);
  }

  // --- Telefonda saklama ---

  /// Aynı oturumun telefondaki son listesini gösterir; sunucudan liste geldiyse etkisizdir.
  Future<void> restore() async {
    final saved = await SessionStore.loadList();
    if (_disposed || saved == null || _known.value) return;
    _restoredAsOf.value = saved.asOf;
    _known.value = true;
    store.seed(saved.rows);
  }

  /// Listenin doğru olduğu bilinen son an.
  DateTime? get asOf {
    final restored = _restoredAsOf.value;
    if (restored != null) return restored;
    final list = _lastListAt, sync = lastSync?.call();
    if (list == null) return null;
    return sync != null && sync.isAfter(list) ? sync : list;
  }

  void _changed() {
    if (_disposed) return;
    _rows.value = store.rows;
    _scheduleSave();
  }

  void _scheduleSave() => _save ??= Timer(_saveDelay, () => unawaited(saveNow()));

  /// Uygulama arka plana geçerken beklemeden yazılır (Android süreci her an öldürebilir).
  Future<void> saveNow() async {
    _save?.cancel();
    _save = null;
    final t = asOf;
    if (_disposed || t == null) return;
    await SessionStore.saveList(store.rows, t);
  }

  void dispose() {
    _disposed = true;
    _gate.dispose();
    _reconcile?.cancel();
    _save?.cancel();
    _rows.dispose();
    _restoredAsOf.dispose();
    _known.dispose();
  }
}

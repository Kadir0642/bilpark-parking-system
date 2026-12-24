// Çevrimdışı giriş kuyruğu. Yalnızca ARAÇ GİRİŞİ bekletilir (ödeme/kaçak/iptal asla).
// Her giriş istemci tarafında bir UUID taşır (checkInRequestId): istek sunucuya ulaşıp yanıt kaybolsa bile
// aynı kayıt tekrar gönderildiğinde sunucu çift kayıt açmaz. Kuyruk SharedPreferences'ta kalıcıdır.
// Giriş saati, memurun girişi yaptığı an (createdAt, UTC) olarak saklanır ve kuyruk gönderiminde
// clientEntryTime ile iletilir; böylece bağlantı kesintisi süresi ücretten düşmez.
//
// Kayıp yok kuralı: onaylanan giriş ağa çıkmadan önce diske yazılır (doğrudan gönderimde de). Kuyruktan yalnızca
//  (a) sunucu kabul edince, (b) kalıcı "gönderilemeyenler" listesine yazılınca, (c) görevli silince (izi kalır) çıkar.

import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'api_client.dart';
import 'backoff.dart';
import 'constants.dart';
import 'durable_store.dart';
import 'format.dart';
import 'local_trace.dart';
import 'plate.dart';
import 'unsent_entries.dart';

/// Rastgele UUID v4 (küçük harf, tireli).
String newRequestId([Random? rng]) {
  final r = rng ?? Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// Plakayı sunucuya gidecek biçime getirir: büyük harf, boşluk/tire yok.
String normalizePlate(String p) => p.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');

class PendingEntry {
  final String requestId;
  final String plate;
  final String street;
  final String type;
  final String side;
  final int? zoneId;
  final String? username;

  /// Yabancı / özel plaka (TR biçimine uymayan): sunucuya foreignPlate=true gider (V10).
  final bool foreign;

  /// Yabancı plakanın isteğe bağlı ülke kodu (1-3 harf A-Z, V11); yalnızca [foreign] iken tutulur.
  final String? foreignCountryCode;

  /// Memurun girişi yaptığı an (UTC).
  final DateTime createdAt;

  PendingEntry({
    required this.requestId,
    required String plate,
    required this.street,
    required this.type,
    required this.side,
    this.zoneId,
    this.username,
    this.foreign = false,
    String? foreignCountryCode,
    DateTime? createdAt,
  })  : plate = normalizePlate(plate),
        foreignCountryCode = foreign ? normalizeCountryCode(foreignCountryCode) : null,
        createdAt = (createdAt ?? DateTime.now()).toUtc();

  /// Aynı giriş (aynı istek kimliği ve saat), gönderen kullanıcı [user] olarak.
  PendingEntry withUser(String? user) => PendingEntry(
      requestId: requestId, plate: plate, street: street, type: type, side: side, zoneId: zoneId, username: user,
      foreign: foreign, foreignCountryCode: foreignCountryCode, createdAt: createdAt);

  Map<String, dynamic> toJson() => {
        'requestId': requestId,
        'plate': plate,
        'street': street,
        'type': type,
        'side': side,
        if (zoneId != null) 'zoneId': zoneId,
        if (username != null) 'username': username,
        if (foreign) 'foreignPlate': true,
        if (foreignCountryCode != null) 'foreignCountryCode': foreignCountryCode,
        'createdAt': createdAt.toIso8601String(), // UTC, 'Z' ekli
      };

  factory PendingEntry.fromJson(Map<String, dynamic> j) => PendingEntry(
        requestId: j['requestId'] as String,
        plate: j['plate'] as String,
        street: j['street'] as String,
        type: j['type'] as String,
        side: j['side'] as String,
        zoneId: (j['zoneId'] as num?)?.toInt(),
        username: j['username'] as String?,
        foreign: j['foreignPlate'] == true, // eski sürüm kayıtlarında alan yok: TR plakası
        foreignCountryCode: parseCountryCode(j['foreignCountryCode']), // eski kayıtlarda yok: kod yok
        createdAt: DateTime.tryParse((j['createdAt'] as String?) ?? ''),
      );

  /// POST /parking/check-in sorgu parametreleri.
  /// withEntryTime: kuyruktan gönderimde memurun giriş saati eklenir (sunucu ±aralık dışını yok sayar).
  Map<String, String> toQuery({bool withEntryTime = false}) => {
        'plate': plate,
        'street': street,
        'type': type,
        'side': side,
        if (zoneId != null) 'zoneId': zoneId.toString(),
        'checkInRequestId': requestId,
        if (foreign) 'foreignPlate': 'true',
        'foreignCountryCode': ?foreignCountryCode,
        if (withEntryTime) 'clientEntryTime': createdAt.toIso8601String(),
      };
}

enum EntryResultKind { sent, conflict, rejected }

class EntrySendResult {
  final EntryResultKind kind;
  final PendingEntry entry;
  final dynamic body; // başarıda sunucu yanıtı (accumulatedDebt için)
  final String? message;

  /// İsteğin gönderildiği an.
  final DateTime sentAt;
  const EntrySendResult(this.kind, this.entry, {this.body, this.message, required this.sentAt});
}

enum DirectKind {
  /// Sunucu kaydetti.
  sent,

  /// Geçici sorun: kayıt kuyrukta, kendiliğinden yeniden denenecek.
  queued,

  /// Sunucu kesin olarak reddetti ([DirectResult.error]).
  rejected,

  /// Aynı plaka zaten beklemede.
  duplicate,
}

class DirectResult {
  final DirectKind kind;
  final dynamic body;
  final ApiException? error;
  const DirectResult(this.kind, {this.body, this.error});
}

enum DiscardResult { done, sending, writeFailed }

class EntryQueue {
  static const String prefsKey = 'pending_check_ins_v1';

  /// Kuyruk isteğinin zaman aşımı. 15 sn'de vazgeçilen istek sunucuda yine de işlenip sonra yeniden gönderilirdi.
  static const Duration sendTimeout = Duration(seconds: 30);

  /// Sunucu 24 saatten eski giriş saatini kabul etmez, yerine isteğin geldiği anı yazar. Bu yaşı geçen kayıt
  /// (yolda geçecek süre için 10 dk pay) sessizce gönderilmez, görevliye sorulur.
  static const Duration maxSilentAge = Duration(hours: 23, minutes: 50);

  /// Bu kadar sunucu hatası (5xx) alan kayıt diğerlerinin arkasına geçer.
  static const int suspectAfter = 3;

  /// Lisans okunur moddayken (423) yeniden deneme aralığı en az bu kadardır.
  static const Duration readOnlyWait = Duration(minutes: 1);

  final Future<dynamic> Function(Map<String, String> query) _send;
  final Future<dynamic> Function(Map<String, String> query) _sendDirect;

  /// Kesin reddedilen girişlerin kalıcı listesi.
  final UnsentEntries unsent;
  final LocalTraceLog _trace;
  final DateTime Function() _now;

  /// Art arda iki kayıt gönderimi arasındaki bekleme (jitterli: bu değerin 0,5-1,5 katı). Bir kesintiden sonra
  /// bütün telefonlar kuyruklarını aynı anda boşaltınca sunucu çökmesin diye gönderim seyrektir.
  final Duration pacing;

  /// Bağlantı dönünce ilk gönderimden önceki en büyük rastgele gecikme (0 ile bu değer arası).
  final Duration startJitter;

  /// Hata sonrası yeniden deneme beklemesi: denemeye göre üstel + jitter (taban/tavan).
  final Duration retryBase;
  final Duration retryCap;

  final Random _rng;

  EntryQueue({
    Future<dynamic> Function(Map<String, String> query)? send,
    UnsentEntries? unsent,
    LocalTraceLog? trace,
    DateTime Function()? now,
    this.pacing = const Duration(milliseconds: 800),
    this.startJitter = const Duration(seconds: 20),
    this.retryBase = const Duration(seconds: 2),
    this.retryCap = const Duration(seconds: 60),
    Random? rng,
  })  : _send = send ?? ((q) => ApiClient.post('/parking/check-in', query: q, timeout: sendTimeout)),
        _sendDirect = send ?? ((q) => ApiClient.post('/parking/check-in', query: q)),
        unsent = unsent ?? UnsentEntries(),
        _trace = trace ?? localTrace,
        _now = now ?? DateTime.now,
        _rng = rng ?? Random();

  static const _store = DurableList<PendingEntry>(prefsKey, fromJson: PendingEntry.fromJson, toJson: _json);
  static Map<String, dynamic> _json(PendingEntry e) => e.toJson();

  Timer? _startTimer; // bağlantı dönünce rastgele gecikmeli başlangıç
  Timer? _retryTimer; // hata sonrası üstel bekleme
  int _failStreak = 0;

  /// Oturum kapandı: hiçbir şey gönderilmez (kayıtlar diskte durur). [load] yeniden açar.
  bool _stopped = false;
  bool _loaded = false;

  /// Şu an doğrudan gönderilen girişler: diskte kuyrukla birlikte durur ama ekranda "beklemede" görünmez.
  /// Uygulama bu sırada ölürse açılışta sıradan kuyruk kaydı olarak geri gelir (aynı requestId: çift kayıt olmaz).
  final List<PendingEntry> _direct = [];
  final Set<Future<void>> _submits = {};

  /// Kayıt başına sunucu hatası sayısı (yalnızca bellekte; saklama biçimi değişmez).
  final Map<String, int> _serverErrors = {};

  /// Görevlinin "şimdiki saatle gönder" dediği eski kayıtlar.
  final Set<String> _confirmedOld = {};
  String? _sendingId;

  /// Başarısız turların üst üste sayısı (başarıda sıfırlanır).
  int get failStreak => _failStreak;

  /// Zamanlanmış başlangıç ya da yeniden deneme var mı?
  bool get hasScheduledFlush => _startTimer != null || _retryTimer != null;

  /// Zamanlanmış başlangıcı/yeniden denemeyi iptal eder (kuyruğun içeriği korunur).
  void cancelScheduled() {
    _startTimer?.cancel();
    _startTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// Oturum kapanıyor: otomatik gönderim durur, içerik diskte kalır.
  void stop() {
    _stopped = true;
    cancelScheduled();
  }

  /// Bağlantı döndü / uygulama öne geldi: kuyruk 0-[startJitter] rastgele gecikmeden sonra boşaltılır.
  /// Zaten zamanlanmış bir başlangıç ya da hata beklemesi varsa onu bozmaz. Kuyruk boşsa hiçbir şey yapmaz.
  void flushLater({Duration? maxJitter}) {
    if (_stopped || items.value.isEmpty || hasScheduledFlush || _flushing != null) return;
    final delay = randomJitter(maxJitter ?? startJitter, _rng);
    _startTimer = Timer(delay, () {
      _startTimer = null;
      unawaited(flush());
    });
  }

  /// Doğrudan bir gönderim az önce başarısız oldu (ör. 503): kuyruk anında yeniden denemez, üstel bekleme +
  /// [retryAfter] ile zamanlar. Zaten zamanlanmış bir başlangıç/yeniden deneme ya da süren gönderim varsa onu bozmaz.
  void retryLater({Duration? retryAfter}) {
    if (_stopped || items.value.isEmpty || hasScheduledFlush || _flushing != null) return;
    _scheduleRetry(retryAfter);
  }

  void _scheduleRetry(Duration? retryAfter) {
    if (_stopped) return;
    _failStreak++;
    _retryTimer?.cancel();
    final wait = backoffDelay(_failStreak, base: retryBase, cap: retryCap, rng: _rng);
    final delay = retryAfter != null && retryAfter > wait ? retryAfter : wait;
    lastRetryDelay = delay;
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(flush());
    });
  }

  /// En son zamanlanan otomatik yeniden deneme beklemesi (test için).
  Duration? lastRetryDelay;

  final ValueNotifier<List<PendingEntry>> items = ValueNotifier(const []);
  final StreamController<EntrySendResult> _results = StreamController<EntrySendResult>.broadcast();
  Stream<EntrySendResult> get results => _results.stream;

  Future<void>? _flushing;

  /// Bu kullanıcının aynı plakalı bekleyen girişi var mı? Başkasının bekleyen kaydı yeni girişi engellemez: o kayıt
  /// ancak sahibi giriş yapınca gider ve araç o zamana kadar sunucuda görünmez.
  bool contains(String plate) {
    final p = normalizePlate(plate);
    return mine.any((e) => e.plate == p);
  }

  bool _ownedByCurrentUser(PendingEntry e) => AppConstants.isMine(e.username);

  /// Kayıt 24 saatten eski ve görevli henüz karar vermedi: gönderilmez, sorulur.
  bool needsDecision(PendingEntry e) =>
      !_confirmedOld.contains(e.requestId) && _now().toUtc().difference(e.createdAt) > maxSilentAge;

  bool _eligible(PendingEntry e) => _ownedByCurrentUser(e) && !needsDecision(e);
  bool _isSuspect(PendingEntry e) => (_serverErrors[e.requestId] ?? 0) >= suspectAfter;

  /// Yeni giriş kuyruğun arkasına mı geçmeli? Yalnızca gerçekten gönderilmeyi bekleyen kayıt varsa; karar bekleyen
  /// eski kayıtlar, başka kullanıcının kayıtları ve sürekli hata alan kayıtlar yeni girişi bekletmez.
  bool get hasEntriesAhead => items.value.any((e) => _eligible(e) && !_isSuspect(e));

  /// Bu oturumdaki kullanıcının henüz sunucuya ulaşmamış girişleri.
  List<PendingEntry> get mine => [..._direct, ...items.value].where(_ownedByCurrentUser).toList();

  /// Diskteki kuyruğu okur ve gönderimi (yeniden) açar. Oturum açılınca çağrılır.
  Future<void> load() async {
    _stopped = false;
    final loaded = await _store.read();
    if (loaded == null) return; // hafıza okunamadı: enqueue/submit yeniden dener
    _loaded = true;
    // load sırasında eklenmiş olanlar korunur
    final cur = items.value;
    items.value = [
      ...loaded.where((l) => !_direct.any((d) => d.requestId == l.requestId)),
      ...cur.where((c) => !loaded.any((l) => l.requestId == c.requestId)),
    ];
  }

  /// Diskteki kayıtlar okunmadan yazılırsa üstlerine yazılır; bu yüzden ilk yazmadan önce okunur.
  Future<void> _ensureLoaded() async {
    if (!_loaded) await load();
  }

  Future<bool> _persist() async => stored = await _store.write([...items.value, ..._direct]);

  /// Son yazma diske gitti mi? false ise kayıt yalnızca bellekte: ekran bunu açıkça söyler.
  bool stored = true;

  /// false: aynı plaka zaten beklemede. Diske yazılıp yazılmadığı [stored] ile görülür.
  Future<bool> enqueue(PendingEntry e) async {
    await _ensureLoaded();
    if (contains(e.plate)) return false;
    items.value = [...items.value, e];
    await _persist();
    return true;
  }

  /// Çevrimiçi giriş: önce diske yazılır, sonra HEMEN gönderilir. Geçici hatada aynı requestId ile kuyrukta kalır.
  /// Kesin ret "gönderilemeyenler" listesine yazılır; tek istisna "araç zaten içeride": kaybolan bir şey yoktur,
  /// görevli mesajı o an ekranda görür.
  Future<DirectResult> submit(PendingEntry e) {
    final f = _submit(e);
    _submits.add(f);
    return f.whenComplete(() => _submits.remove(f));
  }

  Future<DirectResult> _submit(PendingEntry e) async {
    await _ensureLoaded();
    if (contains(e.plate)) return const DirectResult(DirectKind.duplicate);
    _direct.add(e);
    await _persist();

    Future<DirectResult> toQueue(ApiException ex) async {
      _direct.remove(e);
      items.value = [...items.value, e];
      await _persist();
      retryLater(retryAfter: ex.statusCode == 423 ? readOnlyWait : ex.retryAfter);
      return DirectResult(DirectKind.queued, error: ex);
    }

    try {
      final body = await _sendDirect(e.toQuery());
      _direct.remove(e);
      await _persist();
      return DirectResult(DirectKind.sent, body: body);
    } on ApiException catch (ex) {
      if (ex.statusCode == 401 || isTransient(ex)) return toQueue(ex);
      if (ex.code != 'ALREADY_PARKED' && !await unsent.add(UnsentEntry.of(e, ex))) return toQueue(ex);
      _direct.remove(e);
      await _persist();
      return DirectResult(DirectKind.rejected, error: ex);
    }
  }

  Future<void> remove(String requestId) async {
    items.value = items.value.where((e) => e.requestId != requestId).toList();
    _serverErrors.remove(requestId);
    _confirmedOld.remove(requestId);
    await _persist();
  }

  /// Görevli bekleyen girişi sildi (onay ekranda alındı). İz yazılamazsa kayıt silinmez.
  Future<DiscardResult> discard(String requestId) async {
    final e = items.value.where((x) => x.requestId == requestId).firstOrNull;
    if (e == null) return DiscardResult.done;
    if (!_ownedByCurrentUser(e)) return DiscardResult.writeFailed; // ekranda düğmesi yok
    if (_sendingId == requestId) return DiscardResult.sending;
    final t = e.createdAt.toLocal();
    final traced = await _trace.add(LocalTrace(
        plate: e.plate,
        text: 'Bekleyen giriş silindi (giriş ${formatDayMonth(t)} ${formatHm(t)})',
        username: AppConstants.currentUser));
    if (!traced) return DiscardResult.writeFailed;
    if (_sendingId == requestId) return DiscardResult.sending; // iz yazılırken gönderim başladı
    await remove(requestId);
    return DiscardResult.done;
  }

  /// Görevli, 24 saati geçmiş kaydın şimdiki saatle gönderilmesini onayladı.
  void confirmOld(String requestId) {
    _confirmedOld.add(requestId);
    items.value = List.of(items.value); // ekran "karar bekliyor" işaretini kaldırsın
    unawaited(flush());
  }

  /// "Gönderilemeyenler"deki kaydı görevlinin isteğiyle aynı requestId ve saatle yeniden kuyruğa alır.
  /// false: aynı plaka zaten beklemede, kayıt başkasının ya da diske yazılamadı (kayıt listede kalır).
  Future<bool> requeue(UnsentEntry u) async {
    await _ensureLoaded();
    if (!AppConstants.isMine(u.entry.username) || contains(u.entry.plate)) return false;
    final e = u.entry.withUser(AppConstants.currentUser ?? u.entry.username);
    items.value = [...items.value, e];
    if (!await _persist()) {
      items.value = items.value.where((x) => x.requestId != e.requestId).toList();
      await _persist(); // sonradan yeniden yazılacak içerik de geri alınmış hâl olsun
      return false;
    }
    await unsent.remove(u.id);
    unawaited(flush());
    return true;
  }

  /// Sırayla (her seferinde bir kayıt, aralarında [pacing] beklemeyle) gönderir. Eşzamanlı ikinci çağrı süren
  /// gönderimi bekler (hiçbir kayıt iki kez gitmez). Geçici hatada ([isTransient]) kayıtlar KALIR (hiçbiri düşürülmez);
  /// tur durur ve üstel bekleme + jitter (503/429'da Retry-After'dan kısa olmamak üzere) sonra kendiliğinden yeniden denenir.
  Future<void> flush() {
    if (_stopped) return Future.value();
    cancelScheduled();
    return _flushing ??= _doFlush().whenComplete(() => _flushing = null);
  }

  /// Oturum kapanmadan önce: süren doğrudan gönderimler biter, kuyruk bir kez hemen denenir (en çok [limit]).
  Future<void> settle(Duration limit) async {
    Future<void> work() async {
      await Future.wait(_submits.toList());
      if (items.value.any(_eligible)) await flush();
    }

    await work().timeout(limit, onTimeout: () {});
  }

  /// Geçici hata mı (kayıt kalır, yeniden denenir)? 423 (lisans okunur modda) herkes için geçicidir. 409'un yalnızca
  /// CONFLICT kodu geçicidir (aynı anda başka işlem); ALREADY_PARKED gibi kodlar kesindir.
  static bool isTransient(ApiException ex) {
    final s = ex.statusCode;
    return s == null || s >= 500 || s == 429 || s == 408 || s == 423 || (s == 409 && ex.code == 'CONFLICT');
  }

  Future<void> _doFlush() async {
    var sentAny = false;
    final tried = <String>{};
    // Liste her adımda yeniden okunur: tur sürerken eklenen kayıtlar da bu turda gider
    PendingEntry? next({bool freshOnly = false}) => items.value
        .where((e) => !tried.contains(e.requestId) && _eligible(e) && !(freshOnly && _isSuspect(e)))
        .firstOrNull;

    while (!_stopped) {
      final e = next();
      if (e == null) break;
      tried.add(e.requestId);
      if (sentAny && pacing > Duration.zero) {
        // Jitter: 0,5-1,5 x pacing. Bekleme sırasında kayıt kaldırılmış olabilir, o yüzden tekrar denetlenir.
        await Future<void>.delayed(Duration(milliseconds: (pacing.inMilliseconds * (0.5 + _rng.nextDouble())).round()));
        if (_stopped || !items.value.any((x) => x.requestId == e.requestId)) continue;
      }
      _sendingId = e.requestId;
      final sentAt = _now();
      try {
        final body = await _send(e.toQuery(withEntryTime: true));
        sentAny = true;
        _failStreak = 0;
        await remove(e.requestId);
        // Listeye yazılıp kuyruktan silinemeden uygulama öldüyse kayıt iki yerdedir; artık kabul edildi
        await unsent.remove(e.requestId);
        _emit(EntrySendResult(EntryResultKind.sent, e, body: body, sentAt: sentAt));
      } on ApiException catch (ex) {
        final s = ex.statusCode;
        if (s == 401) return; // oturum: kayıtlar kalır; giriş yapılınca / öne gelince denenir
        if (isTransient(ex)) {
          // 503 sunucunun genel yoğunluğudur; diğer 5xx tek bir kayda özgü olabilir ve arkasındakileri tıkamamalı
          if (s != null && s >= 500 && s != 503) {
            _serverErrors.update(e.requestId, (n) => n + 1, ifAbsent: () => 1);
            if (_isSuspect(e)) {
              await _moveToEnd(e.requestId);
              if (next(freshOnly: true) != null) {
                sentAny = true; // sunucuya gitti: sonrakinden önce yine de bekle
                continue;
              }
            }
          }
          _scheduleRetry(s == 423 ? readOnlyWait : ex.retryAfter);
          return; // ağ/sunucu yoğun: kayıtlar kalır, bekleyip tekrar denenir
        }
        sentAny = true; // sunucuya gitti (reddedildi): sonrakinden önce yine de bekle
        if (s == 409 && ex.code == 'DUPLICATE_REQUEST') {
          await remove(e.requestId);
          _emit(EntrySendResult(EntryResultKind.sent, e, sentAt: sentAt)); // zaten işlenmiş
          continue;
        }
        // Önce kalıcı listeye, sonra kuyruktan: arada uygulama ölürse kayıt en az bir yerde durur
        if (!await unsent.add(UnsentEntry.of(e, ex))) continue; // yazılamadı: kuyrukta kalır, aşağıda yeniden denenir
        await remove(e.requestId);
        _emit(EntrySendResult(s == 409 ? EntryResultKind.conflict : EntryResultKind.rejected, e,
            message: ex.message, sentAt: sentAt));
      } finally {
        _sendingId = null;
      }
    }
    if (items.value.any(_eligible)) _scheduleRetry(null); // arkaya alınan ya da yazılamayan kayıtlar
  }

  Future<void> _moveToEnd(String requestId) async {
    final e = items.value.firstWhere((x) => x.requestId == requestId);
    items.value = [...items.value.where((x) => x.requestId != requestId), e];
    await _persist();
  }

  void _emit(EntrySendResult r) {
    if (!_results.isClosed) _results.add(r);
  }
}

/// Uygulamanın tek giriş kuyruğu.
final EntryQueue entryQueue = EntryQueue(unsent: unsentEntries);

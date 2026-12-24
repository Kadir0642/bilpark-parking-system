// Ödeme ve kaçak işlemlerinin kalıcı günlüğü. Görevli onayladığı an (geri alma süresi başlamadan) diske yazılır;
// yalnızca KESİN bir sonuçla kapanır: sunucu kaydetti, görevli geri aldı ya da görevli listeden kaldırdı (izi kalır).
//
// Değişmez kurallar:
//  - İşlem çevrimdışı kuyruğa alınmaz ve ASLA kendiliğinden yeniden gönderilmez: çıkış uç noktasında henüz istek
//    kimliği yok, ikinci istek aynı plakanın YENİ kalışını kapatabilir.
//  - Sonuç belirsizse (zaman aşımı, kopan bağlantı, uygulamanın ölmesi) sunucuya aracın durumu sorulur.
//  - Görevli "kaydet" dese bile önce aracın hâlâ AYNI kalışta (giriş saati) olduğu doğrulanır.
//
// checkOutRequestId geldiğinde değişecek tek yer: [ExitIntent.toQuery] (kimlik zaten [ExitIntent.id]'de saklı).

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'api_client.dart';
import 'backoff.dart';
import 'constants.dart';
import 'durable_store.dart';
import 'entry_queue.dart' show newRequestId;
import 'format.dart';
import 'local_trace.dart';

enum ExitKind {
  checkOut('Ödeme'),
  runaway('Kaçak');

  final String label;
  const ExitKind(this.label);
}

enum ExitState {
  /// Geri alma süresi işliyor; istek henüz çıkmadı.
  waiting,

  /// İstek yolda.
  sending,

  /// Sonuç bilinmiyor; sunucudan sorulacak.
  unknown,

  /// Sunucuda bu işlem yok (reddedildi ya da araç hâlâ içeride). Görevli karar verir.
  notSaved,

  /// Araç başka bir işlemle kapanmış ya da kaydı bulunamadı; yalnızca bilgi.
  closedElsewhere,
}

class ExitIntent {
  /// İstemci kimliği (UUID); ileride checkOutRequestId olarak gönderilecek.
  final String id;
  final ExitKind kind;
  final String plate;
  final bool foreign;
  final String? countryCode;
  final String? method; // CASH | POS | SUBSCRIPTION (yalnızca ödeme)
  final double amount;

  /// Hangi kalış: sunucudaki park yeri kaydı ve giriş saati (sunucunun verdiği metin, saat dilimsiz).
  final int? spotId;
  final String? entryTime;
  final String? username;
  final DateTime createdAt; // UTC
  final ExitState state;

  /// Bu duruma özgü açıklama; yoksa [explanation] genel metni verir.
  final String? message;

  /// notSaved iken yeniden göndermek anlamlı mı?
  final bool retryable;

  ExitIntent({
    String? id,
    required this.kind,
    required this.plate,
    this.foreign = false,
    this.countryCode,
    this.method,
    required this.amount,
    this.spotId,
    this.entryTime,
    this.username,
    DateTime? createdAt,
    this.state = ExitState.waiting,
    this.message,
    this.retryable = false,
  })  : id = id ?? newRequestId(),
        createdAt = (createdAt ?? DateTime.now()).toUtc();

  ExitIntent _with({ExitState? state, String? message, bool retryable = false, double? amount}) => ExitIntent(
      id: id, kind: kind, plate: plate, foreign: foreign, countryCode: countryCode, method: method,
      amount: amount ?? this.amount, spotId: spotId, entryTime: entryTime, username: username, createdAt: createdAt,
      state: state ?? this.state, message: message, retryable: retryable);

  DateTime? get entry => entryTime == null ? null : DateTime.tryParse(entryTime!);

  /// Aynı kalış mı? Sunucu saati kayda geçerken kesirli saniyeyi yuvarlayabilir, o yüzden 1 sn pay var.
  bool sameStay(Object? otherEntryTime) {
    final a = entry, b = DateTime.tryParse('$otherEntryTime');
    return a != null && b != null && a.difference(b).abs() < const Duration(seconds: 1);
  }

  String get path => kind == ExitKind.checkOut ? '/parking/check-out' : '/parking/runaway';
  Map<String, String> toQuery() => {
        'plate': plate,
        if (kind == ExitKind.checkOut) 'paymentMethod': ?method,
      };

  /// "Ödeme ₺50 Nakit" / "Kaçak ₺50"
  String get summary =>
      kind == ExitKind.checkOut ? 'Ödeme ${formatMoney(amount)} ${methodLabel(method)}' : 'Kaçak ${formatMoney(amount)}';

  /// Görevliye gösterilen tek cümle: ne oldu, ne yapmalı.
  String get explanation {
    final pay = kind == ExitKind.checkOut;
    return switch (state) {
      ExitState.unknown =>
        pay ? 'Sonucu kontrol ediliyor. Yeniden ödeme almayın.' : 'Sonucu kontrol ediliyor. Beklemeniz yeterli.',
      ExitState.notSaved => message ??
          (pay
              ? 'Ödeme henüz sisteme geçmedi. “Ödemeyi kaydet” düğmesine basın.'
              : 'Kaçak kaydı henüz sisteme geçmedi. “Kaçak kaydet” düğmesine basın.'),
      _ => message ?? '',
    };
  }

  // Diskte yalnızca kesinleşen durumlar ayrılır; bekleyen/yolda/belirsiz olan her şey 'open' yazılır,
  // açılışta "sonucu belirsiz" olarak geri gelir.
  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.name,
        'plate': plate,
        if (foreign) 'foreign': true,
        if (countryCode != null) 'countryCode': countryCode,
        if (method != null) 'method': method,
        'amount': amount,
        if (spotId != null) 'spotId': spotId,
        if (entryTime != null) 'entryTime': entryTime,
        if (username != null) 'username': username,
        'createdAt': createdAt.toIso8601String(),
        'state': switch (state) {
          ExitState.notSaved || ExitState.closedElsewhere => state.name,
          _ => 'open',
        },
        if (message != null) 'message': message,
        if (retryable) 'retryable': true,
      };

  factory ExitIntent.fromJson(Map<String, dynamic> j) => ExitIntent(
        id: j['id'] as String,
        kind: ExitKind.values.byName(j['kind'] as String),
        plate: j['plate'] as String,
        foreign: j['foreign'] == true,
        countryCode: j['countryCode'] as String?,
        method: j['method'] as String?,
        amount: (j['amount'] as num?)?.toDouble() ?? 0,
        spotId: (j['spotId'] as num?)?.toInt(),
        entryTime: j['entryTime'] as String?,
        username: j['username'] as String?,
        createdAt: DateTime.tryParse('${j['createdAt']}'),
        state: switch (j['state']) {
          'notSaved' => ExitState.notSaved,
          'closedElsewhere' => ExitState.closedElsewhere,
          _ => ExitState.unknown,
        },
        message: j['message'] as String?,
        retryable: j['retryable'] == true,
      );
}

enum ExitEventKind {
  /// Sunucu işlemi kaydetti ([ExitEvent.body] yanıt).
  saved,

  /// Sonucu belirsizdi; sunucuda kayıtlı olduğu doğrulandı.
  confirmed,

  /// Kesinleşmedi ya da kaydedilmedi; ayrıntı intent.state ve intent.message'da.
  problem,
}

class ExitEvent {
  final ExitEventKind kind;
  final ExitIntent intent;
  final dynamic body;
  const ExitEvent(this.kind, this.intent, {this.body});
}

enum RetryOutcome {
  /// Yeniden gönderildi; sonucu olaylarla gelir.
  sent,

  /// Gönderilmedi: araç artık o kalışta içeride değil, kayıt durumuna göre güncellendi.
  resolved,

  /// Görevli yeni tutarı onaylamadı.
  cancelled,

  /// Sunucuya sorulamadı; hiçbir şey gönderilmedi.
  unreachable,
}

class ExitJournal {
  static const String prefsKey = 'exit_journal_v1';
  static const Duration undoWindow = Duration(seconds: 5);

  /// Belirsiz sonuçtan sonra ilk sorgu bu kadar bekler (sunucu isteği hâlâ işliyor olabilir).
  static const Duration firstCheckDelay = Duration(seconds: 3);

  final Future<dynamic> Function(String path, Map<String, String> query) _post;
  final Future<dynamic> Function(String path, Map<String, String> query) _get;
  final LocalTraceLog _trace;

  ExitJournal({
    Future<dynamic> Function(String path, Map<String, String> query)? post,
    Future<dynamic> Function(String path, Map<String, String> query)? get,
    LocalTraceLog? trace,
  })  : _post = post ?? ((p, q) => ApiClient.post(p, query: q)),
        _get = get ?? ((p, q) => ApiClient.get(p, query: q)),
        _trace = trace ?? localTrace;

  static const _store = DurableList<ExitIntent>(prefsKey, fromJson: ExitIntent.fromJson, toJson: _json);
  static Map<String, dynamic> _json(ExitIntent i) => i.toJson();

  /// En yeni önce.
  final ValueNotifier<List<ExitIntent>> items = ValueNotifier(const []);
  final StreamController<ExitEvent> _events = StreamController<ExitEvent>.broadcast();
  Stream<ExitEvent> get events => _events.stream;

  final Map<String, Timer> _undoTimers = {};
  final Map<String, DateTime> _deadlines = {};
  final Map<String, Future<void>> _running = {}; // kayıt başına tek iş (gönderim ya da sorgu)
  Timer? _checkTimer;
  int _checkFailures = 0;
  bool _loaded = false;
  bool _stopped = false;

  ExitIntent? _find(String id) => items.value.where((i) => i.id == id).firstOrNull;

  /// Ortak telefonda başka görevlinin kaydı onun oturumunu bekler: bu oturumla sorulmaz (başka sahadaki araç "içeride
  /// değil" görünürdü), gönderilmez, silinmez ve yerine yenisi yazılmaz.
  static bool _mine(ExitIntent i) => AppConstants.isMine(i.username);

  /// Bu kalış için sürmekte olan ya da sonucu bilinmeyen işlem (varken ikinci bir işlem başlatılamaz).
  ExitIntent? openFor(String plate, Object? entryTime) => items.value
      .where((i) =>
          _mine(i) &&
          i.plate == plate &&
          (i.state == ExitState.waiting || i.state == ExitState.sending || i.state == ExitState.unknown) &&
          (i.entry == null || entryTime == null || i.sameStay(entryTime)))
      .firstOrNull;

  Iterable<ExitIntent> get waiting => items.value.where((i) => i.state == ExitState.waiting);

  /// Geri alma süresinden kalan saniye.
  int secondsLeft(String id) {
    final d = _deadlines[id];
    final ms = d == null ? undoWindow.inMilliseconds : d.difference(DateTime.now()).inMilliseconds;
    return ms <= 0 ? 0 : (ms + 999) ~/ 1000;
  }

  /// Diskteki günlüğü okur. Bellekte olmayan ve kesinleşmemiş her kayıt "sonucu belirsiz" olarak gelir.
  Future<void> load() async {
    _stopped = false;
    if (_loaded) return;
    final disk = await _store.read();
    if (disk == null || _loaded) return;
    _loaded = true;
    final cur = items.value;
    items.value = [...cur, ...disk.where((d) => !cur.any((c) => c.id == d.id))];
  }

  Future<bool> _persist() => _store.write(items.value);

  Future<bool> _update(ExitIntent next) {
    items.value = [for (final i in items.value) i.id == next.id ? next : i];
    return _persist();
  }

  Future<void> _close(String id) async {
    items.value = items.value.where((i) => i.id != id).toList();
    _deadlines.remove(id);
    await _persist();
  }

  void _emit(ExitEventKind kind, ExitIntent i, {dynamic body}) => _events.add(ExitEvent(kind, i, body: body));

  /// Onaylanan işlemi günlüğe yazar, SONRA geri alma süresini başlatır; süre dolunca gönderir.
  /// null: bu kalış için zaten bir işlem sürüyor. false: başladı ama diske yazılamadı (ekran bunu söyler).
  Future<bool?> begin(ExitIntent intent) async {
    await load();
    if (openFor(intent.plate, intent.entryTime) != null) return null;
    items.value = [
      intent,
      // aynı kalışın daha önce kaydedilememiş işlemi: yenisi onun yerine geçer
      ...items.value.where((i) => !(_mine(i) && i.plate == intent.plate && i.sameStay(intent.entryTime))),
    ];
    final stored = await _persist();
    if (_find(intent.id)?.state != ExitState.waiting) return stored; // yazılırken geri alındı ya da hemen gönderildi
    _deadlines[intent.id] = DateTime.now().add(undoWindow);
    _undoTimers[intent.id] = Timer(undoWindow, () => sendNow(intent.id));
    return stored;
  }

  /// true: geri alındı, sunucuya hiçbir şey gitmedi. İstek çıktıysa false.
  Future<bool> undo(String id) async {
    if (_find(id)?.state != ExitState.waiting) return false;
    _undoTimers.remove(id)?.cancel();
    await _close(id);
    return true;
  }

  Future<void> _single(String id, Future<void> Function() work) =>
      _running[id] ??= work().whenComplete(() {
        _running.remove(id); // değeri DÖNDÜRME: whenComplete dönen Future'ı bekler, o da bu işin kendisidir
      });

  /// Geri alma süresini beklemeden gönderir.
  Future<void> sendNow(String id) => _single(id, () async {
        final i = _find(id);
        if (i != null && _mine(i) && i.state == ExitState.waiting) await _execute(i);
      });

  Future<void> _execute(ExitIntent i) async {
    _undoTimers.remove(i.id)?.cancel();
    final sending = i._with(state: ExitState.sending);
    items.value = [for (final x in items.value) x.id == i.id ? sending : x]; // diskte zaten 'open'
    try {
      final body = await _post(i.path, i.toQuery());
      await _close(i.id);
      _emit(ExitEventKind.saved, sending, body: body);
    } on ApiException catch (ex) {
      final s = ex.statusCode;
      final gone = ex.code == 'ALREADY_PROCESSED' || ex.code == 'VEHICLE_NOT_FOUND';
      if (s == null || s >= 500 || s == 408 || gone) {
        // Sunucu işlemiş olabilir (ya da araç başka bir işlemle kapandı): karar sunucudaki kayda bakılarak verilir
        final next = sending._with(state: ExitState.unknown);
        await _update(next);
        if (!gone) _emit(ExitEventKind.problem, next);
        _scheduleCheck(gone ? Duration.zero : (ex.retryAfter ?? firstCheckDelay));
        return;
      }
      final again = s == 401 || s == 429 || ex.code == 'CONFLICT'; // geçici: genel metin "kaydet" düğmesini gösterir
      final next = sending._with(
          state: ExitState.notSaved, message: again ? null : ex.message, retryable: again || s == 423);
      await _update(next);
      _emit(ExitEventKind.problem, next);
    }
  }

  // --- Sonucu sunucudan öğrenme ---

  void _scheduleCheck(Duration delay) {
    if (_stopped) return;
    _checkTimer?.cancel();
    _checkTimer = Timer(delay, () => unawaited(checkOpen()));
  }

  /// Sonucu belirsiz ve kaydedilememiş işlemleri sunucudan sorar. Açılışta, bağlantı gelince ve belirsiz sonuçtan
  /// sonra çağrılır. Yalnızca OKUR.
  Future<void> checkOpen() async {
    _checkTimer?.cancel();
    _checkTimer = null;
    for (final i in items.value) {
      if (_stopped) return;
      if (i.state == ExitState.unknown || i.state == ExitState.notSaved) await check(i.id);
    }
    if (_stopped || !items.value.any((i) => _mine(i) && i.state == ExitState.unknown)) {
      _checkFailures = 0;
      return;
    }
    if (_checkTimer == null) {
      _checkFailures++;
      _scheduleCheck(backoffDelay(_checkFailures, base: const Duration(seconds: 5), cap: const Duration(seconds: 60)));
    }
  }

  /// Canlı olay: bu plaka çıktı, iptal edildi ya da yeniden girdi. Açık bir kayıt varsa durumu yeniden sorulur.
  void onVehicleEvent(Object? plate) {
    if (items.value.any((i) => _mine(i) && i.plate == plate && (i.state == ExitState.unknown || i.state == ExitState.notSaved))) {
      _scheduleCheck(const Duration(milliseconds: 300));
    }
  }

  /// Tek kaydı sunucudan sorar; ulaşılamazsa durum değişmez.
  Future<void> check(String id) => _single(id, () async {
        final i = _find(id);
        if (i == null || !_mine(i) || (i.state != ExitState.unknown && i.state != ExitState.notSaved)) return;
        try {
          await _resolve(i, await _currentStay(i));
        } on ApiException {
          // cevap yok: bilinmiyor olarak kalır, sonra yeniden sorulur
        }
      });

  /// Araç şu an içerideyse ücret önizlemesi, değilse null.
  Future<Map?> _currentStay(ExitIntent i) async {
    try {
      final r = await _get('/parking/fee-preview', {'plate': i.plate});
      return r is Map ? r : null;
    } on ApiException catch (ex) {
      // 404/409: içeride değil. 403: plaka şimdi başka sahada, yani bu kalış bitmiş.
      if (ex.statusCode == 404 || ex.statusCode == 403 || ex.code == 'ALREADY_PROCESSED') return null;
      rethrow;
    }
  }

  Future<void> _resolve(ExitIntent i, Map? stay) async {
    if (stay != null && (i.entry == null || i.sameStay(stay['entryTime']))) {
      if (i.state == ExitState.notSaved) return; // nedeni zaten biliniyor
      final next = i._with(
          state: ExitState.notSaved,
          message: i.entry == null ? 'Bu işlem sisteme geçmedi. Araca dokunup işlemi yeniden yapın.' : null,
          retryable: i.entry != null);
      await _update(next);
      _emit(ExitEventKind.problem, next);
      return;
    }
    final rec = await _recordOf(i);
    if (rec != null && _isOurs(i, rec)) {
      await _close(i.id);
      _emit(ExitEventKind.confirmed, i, body: rec);
      return;
    }
    final next = i._with(state: ExitState.closedElsewhere, message: _closedText(rec));
    await _update(next);
    _emit(ExitEventKind.problem, next);
  }

  /// Bu kalışın kapanış kaydı (plaka + giriş saati); yoksa null.
  Future<Map?> _recordOf(ExitIntent i) async {
    try {
      final r = await _get('/parking/history/search', {'plate': i.plate});
      if (r is! List) return null;
      return r.whereType<Map>().where((x) => x['licensePlate'] == i.plate && i.sameStay(x['entryTime'])).firstOrNull;
    } on ApiException catch (ex) {
      if (ex.statusCode == 404) return null; // kayıt yok
      rethrow;
    }
  }

  static bool _isOurs(ExitIntent i, Map rec) =>
      rec['status'] == (i.kind == ExitKind.checkOut ? 'PAID' : 'RUNAWAY') &&
      (i.username == null || rec['collectedByUsername'] == i.username);

  static String _closedText(Map? rec) {
    if (rec == null) return 'Araç içeride değil, çıkış kaydı da bulunamadı. Yöneticinize haber verin.';
    final t = DateTime.tryParse('${rec['exitTime']}');
    final who = rec['collectedByUsername'];
    final how = switch (rec['status']) {
      'PAID' => 'Bu araç ödeme alınarak çıkarılmış',
      'RUNAWAY' => 'Bu araç kaçak olarak çıkarılmış',
      _ => 'Bu aracın girişi iptal edilmiş',
    };
    final detail = [?who, if (t != null) formatHm(t)].join(', ');
    return '$how${detail.isEmpty ? '' : ' ($detail)'}. Siz de ödeme aldıysanız yöneticinize haber verin.';
  }

  /// Görevlinin isteğiyle yeniden gönderir. Önce aracın aynı kalışta içeride olduğu doğrulanır. Sunucunun şimdiki
  /// tutarı alınandan farklıysa [confirmAmount] sorulur (sunucu ücreti kendi saatine göre hesaplar).
  Future<RetryOutcome> retry(String id, {required Future<bool> Function(double serverAmount) confirmAmount}) async {
    var outcome = RetryOutcome.resolved;
    await _running[id]; // süren sorgu varsa önce o bitsin
    await _single(id, () async {
      var i = _find(id);
      if (i == null || !_mine(i) || i.state != ExitState.notSaved || !i.retryable) return;
      try {
        final stay = await _currentStay(i);
        if (stay == null || !i.sameStay(stay['entryTime'])) return await _resolve(i, stay);
        final fee = stay['fee'];
        if (fee is num && i.method != 'SUBSCRIPTION' && (fee - i.amount).abs() >= 0.01) {
          if (i.kind == ExitKind.checkOut && !await confirmAmount(fee.toDouble())) {
            outcome = RetryOutcome.cancelled;
            return;
          }
          i = i._with(amount: fee.toDouble());
        }
      } on ApiException {
        outcome = RetryOutcome.unreachable;
        return;
      }
      outcome = RetryOutcome.sent;
      // Diskte yeniden 'open': bu gönderimin sonucu da belirsiz kalabilir
      await _update(i._with(state: ExitState.sending));
      await _execute(i);
    });
    return outcome;
  }

  /// Görevli listeden kaldırdı; izi kalır. false: iz yazılamadı ya da işlem o an sürüyor, kayıt duruyor.
  Future<bool> dismiss(String id) async {
    final i = _find(id);
    if (i == null) return true;
    if (!_mine(i) || i.state == ExitState.waiting || i.state == ExitState.sending) return false;
    final note = switch (i.state) {
      ExitState.unknown => 'sonucu bilinmiyordu',
      ExitState.notSaved => 'sunucuda kayıtlı değildi',
      _ => 'araç başka işlemle kapanmıştı',
    };
    final traced = await _trace.add(
        LocalTrace(plate: i.plate, text: '${i.summary} listeden kaldırıldı ($note)', username: AppConstants.currentUser));
    if (!traced || _find(id)?.state == ExitState.sending) return false;
    await _close(id);
    return true;
  }

  // --- Oturum kapanışı ---

  /// Bekleyen işlemleri hemen gönderir, süren gönderimlerin sonucunu ve belirsiz kalanların sorgusunu en çok
  /// [limit] kadar bekler. Süre dolarsa işler arkada sürer; günlük diskte kaldığı için hiçbir şey kaybolmaz.
  Future<void> settle(Duration limit) async {
    Future<void> work() async {
      await Future.wait([for (final i in waiting.toList()) sendNow(i.id)]);
      await Future.wait(_running.values.toList());
      await Future.wait([
        for (final i in items.value)
          if (i.state == ExitState.unknown) check(i.id)
      ]);
    }

    await work().timeout(limit, onTimeout: () {});
  }

  /// Oturum kapandı: otomatik iş durur. Geri alma süresi işleyen kayıt gönderilemez; belirsiz olarak saklanır.
  void stop() {
    _stopped = true;
    _checkTimer?.cancel();
    _checkTimer = null;
    for (final t in _undoTimers.values) {
      t.cancel();
    }
    _undoTimers.clear();
    if (waiting.isEmpty) return;
    items.value = [for (final i in items.value) i.state == ExitState.waiting ? i._with(state: ExitState.unknown) : i];
  }
}

/// Uygulamanın tek ödeme/kaçak günlüğü.
final ExitJournal exitJournal = ExitJournal();

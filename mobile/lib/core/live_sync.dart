// Anlık senkron istemcisi (SSE). Sözleşme: docs/api-canli-senkron.md (bağlanma ve kare biçimi: api-asama3.md §5).
// Akış: GET /sync (baz sürüm) -> reload -> GET /events?since=<sürüm>. Kopunca üstel beklemeyle akış yeniden açılır;
// eksik olayları akışın kendisi since'ten oynatır, ayrıca /sync gerekmez.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'api_client.dart';
import 'app_info.dart';
import 'backoff.dart';
import 'constants.dart';
import 'sync_event.dart';

export 'sync_event.dart' show SyncEvent, SyncCursor;

enum LiveStatus { connecting, online, reconnecting, offline }

/// Ekran verisinin baştan yüklenmesi gereken anlar.
enum SyncReload {
  /// Oturumun başlangıç sürümü alındı.
  baseline,

  /// Arada kaçan olaylar oynatılamıyor.
  reset,
}

class _Unauthorized implements Exception {}

class _Failure implements Exception {
  final String reason;

  /// 503/429'daki Retry-After (varsa): bir sonraki bekleme bundan kısa olmaz.
  final Duration? retryAfter;
  _Failure(this.reason, {this.retryAfter});
  @override
  String toString() => 'LiveSync: $reason';
}

/// Yeniden bağlanma beklemesi: 1-2-4-8-16-32-45 sn (üst sınır 45 sn) ve jitter (değerin %50-100'ü).
/// Jitter, sunucu yeniden başlayınca bütün telefonların aynı saniyelerde geri bağlanmasını önler.
Duration defaultReconnectBackoff(int attempt, [Random? rng]) =>
    backoffDelay(attempt, base: const Duration(seconds: 1), cap: const Duration(seconds: 45), rng: rng);

Duration _defaultBackoff(int attempt) => defaultReconnectBackoff(attempt);

class LiveSync {
  final String apiBase;
  final Future<String?> Function() token;
  final Future<String> Function()? deviceId;
  final http.Client Function() _clientFactory;
  final Duration heartbeatTimeout;
  final Duration Function(int attempt) _backoff;
  final int offlineAfterFailures;

  /// HEARTBEAT'teki sürüm geride kalmayı gösterse de (başka bölgelerin olayları da sürümü artırır) /sync?since
  /// çağrısı en çok bu aralıkla yapılır. Akış sıralı ve güvenilirdir; kopmada zaten catch-up çalışır.
  final Duration heartbeatCatchUpMinInterval;

  /// 401 alınınca oturumun gerçekten geçersiz olup olmadığını teyit eder. false dönerse (sunucu yoğun, ağ hatası)
  /// oturum KAPATILMAZ; hata sayılıp beklemeyle yeniden denenir. null: her 401 gerçek sayılır.
  Future<bool> Function()? verifyUnauthorized;

  /// Kısa istekler (/sync) için uygulamanın kalıcı istemcisi; burada kapatılmaz. null: her istekte yeni istemci.
  /// Akış (/events) her zaman kendi istemcisini kullanır, çünkü durdurmak için kapatılması gerekir.
  final http.Client Function()? _requestClient;

  /// /sync ağ hatası aldı (yanıt değil): havuzdaki bağlantılar ölmüş olabilir.
  final void Function()? _onRequestError;

  /// Akış imleci (`C`). Araç listesi deposu aynı nesneyi kullanır.
  final SyncCursor cursor;

  LiveSync({
    SyncCursor? cursor,
    required this.apiBase,
    required this.token,
    this.deviceId,
    http.Client Function()? clientFactory,
    this._requestClient,
    this._onRequestError,
    this.heartbeatTimeout = const Duration(seconds: 60),
    Duration Function(int attempt)? backoff,
    this.offlineAfterFailures = 3,
    this.heartbeatCatchUpMinInterval = const Duration(seconds: 90),
    this.verifyUnauthorized,
  })  : cursor = cursor ?? SyncCursor(),
        _clientFactory = clientFactory ?? http.Client.new,
        _backoff = backoff ?? _defaultBackoff;

  DateTime? _lastHeartbeatCatchUp;
  Duration? _retryAfter; // son 503/429 yanıtındaki Retry-After; bir sonraki beklemede tüketilir

  final ValueNotifier<LiveStatus> status = ValueNotifier(LiveStatus.connecting);

  /// Son başarılı kare / senkron zamanı.
  final ValueNotifier<DateTime?> lastSync = ValueNotifier(null);

  /// 401 geldiğinde (yeniden denemeden) çağrılır.
  void Function()? onUnauthorized;

  /// USER_DEACTIVATED olayında çağrılır; senkron durdurulur.
  void Function()? onDeactivated;

  final StreamController<SyncEvent> _events = StreamController<SyncEvent>.broadcast();
  final StreamController<SyncReload> _reloads = StreamController<SyncReload>.broadcast();

  Stream<SyncEvent> get events => _events.stream;

  /// Ekranların verisini baştan yüklemesi gereken anlar.
  Stream<SyncReload> get reloads => _reloads.stream;

  int? get version => cursor.value;

  int? _zoneId;
  int _gen = 0;
  bool _running = false;
  bool _disposed = false;
  int _failures = 0;
  bool _paused = false;
  Object? _catching; // süren eksik tamamlamanın kimliği; yoksa null
  void Function(Object error)? _breakStream; // açık akışı hatayla bitirir
  bool _broken = false; // akış bitiriliyor: kapanana kadar gelen kareler işlenmez
  final List<SyncEvent> _held = []; // /sync uçuştayken akıştan gelen olaylar
  int _epoch = 0; // başlangıç ve RESET'te artar; öncesinde atılmış /sync yanıtı kullanılmaz
  final Set<http.Client> _clients = {};
  Timer? _sleepTimer;
  Completer<void>? _sleepC;

  bool _alive(int gen) => !_disposed && _running && gen == _gen;

  /// Senkronu başlatır. [zoneId] verilirse başka bölümlerin ZONE olayları atılır (admin: null).
  Future<void> start({int? zoneId}) async {
    if (_disposed) return;
    _halt();
    _zoneId = zoneId;
    cursor.reset(null);
    _failures = 0;
    _running = true;
    _paused = false;
    status.value = LiveStatus.connecting;
    final gen = ++_gen;
    unawaited(_loop(gen));
  }

  Future<void> stop() async {
    _paused = false;
    _halt();
    if (!_disposed) status.value = LiveStatus.offline;
  }

  /// Uygulama uzun süredir arka planda: bağlantı ve zamanlayıcılar kapanır, imleç korunur.
  void pause() {
    if (_disposed || !_running) return;
    _halt();
    _paused = true;
    status.value = LiveStatus.reconnecting;
  }

  /// Uygulama öne geldi: duraklatıldıysa kaldığı sürümden (`since`) sürer, değilse geri çekilme beklemesi atlanır.
  void resume() {
    if (_disposed) return;
    if (!_paused) return reconnectNow();
    _paused = false;
    _failures = 0;
    _running = true;
    unawaited(_loop(++_gen));
  }

  /// Geri çekilme beklemesini atla.
  void reconnectNow() {
    final c = _sleepC;
    if (c != null && !c.isCompleted) c.complete();
  }

  void dispose() {
    if (_disposed) return;
    _halt();
    _disposed = true;
    _events.close();
    _reloads.close();
    status.dispose();
    lastSync.dispose();
  }

  // --- İç işleyiş ---

  /// Her şeyi eşzamanlı durdurur: döngü, zamanlayıcılar, açık http istemcileri.
  void _halt() {
    _running = false;
    _gen++;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    final c = _sleepC;
    if (c != null && !c.isCompleted) c.complete();
    _sleepC = null;
    _catching = null;
    _held.clear();
    _breakStream?.call(_Failure('durduruldu'));
    for (final cl in _clients.toList()) {
      cl.close();
    }
    _clients.clear();
  }

  void _setStatus(LiveStatus s) {
    if (!_disposed) status.value = s;
  }

  void _touch() {
    if (!_disposed) lastSync.value = DateTime.now();
  }

  void _unauthorized(int gen) {
    if (!_alive(gen)) return;
    _halt();
    _setStatus(LiveStatus.offline);
    onUnauthorized?.call();
  }

  /// 401 alındı: oturum gerçekten geçersizse akış durdurulur ve true döner (çağıran çıkar).
  /// Teyit "geçersiz değil" derse (sunucu yoğun, ağ hatası) false döner: çağıran bunu sıradan hata sayar,
  /// oturum kapatılmaz. Akış bu arada durdurulduysa true döner.
  Future<bool> _confirmUnauthorized(int gen) async {
    final verify = verifyUnauthorized;
    if (verify != null) {
      var invalid = false;
      try {
        invalid = await verify();
      } catch (_) {
        invalid = false;
      }
      if (!_alive(gen)) return true;
      if (!invalid) return false;
    }
    _unauthorized(gen);
    return true;
  }

  /// Başarısız deneme: durum reconnecting, yeterince üst üste olunca offline.
  /// [cause] 503/429 Retry-After taşıyorsa sonraki bekleme bundan kısa olmaz.
  void _fail([Object? cause]) {
    _failures++;
    if (cause is _Failure && cause.retryAfter != null) _retryAfter = cause.retryAfter;
    _setStatus(_failures >= offlineAfterFailures ? LiveStatus.offline : LiveStatus.reconnecting);
  }

  /// Bir sonraki yeniden bağlanma beklemesi: üstel + jitter, varsa Retry-After'dan kısa değil.
  Duration _nextDelay() {
    final b = _backoff(_failures);
    final r = _retryAfter;
    _retryAfter = null;
    return r != null && r > b ? r : b;
  }

  Duration? _retryAfterOf(http.BaseResponse r) => parseRetryAfter(r.headers['retry-after'], cap: const Duration(seconds: 60));

  Future<void> _sleep(int gen, Duration d) async {
    if (!_alive(gen)) return;
    final c = Completer<void>();
    _sleepC = c;
    _sleepTimer = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    await c.future;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (identical(_sleepC, c)) _sleepC = null;
  }

  Future<Map<String, String>> _headers({bool stream = false}) async {
    final h = <String, String>{};
    final t = await token();
    if (t != null) h['Authorization'] = 'Bearer $t';
    final d = deviceId;
    if (d != null) h['X-Device-Id'] = await d();
    h.addAll(await AppInfo.headers());
    if (stream) {
      h['Accept'] = 'text/event-stream';
      h['Cache-Control'] = 'no-cache';
    }
    return h;
  }

  http.Client _newClient() {
    final c = _clientFactory();
    _clients.add(c);
    return c;
  }

  void _release(http.Client c) {
    _clients.remove(c);
    c.close();
  }

  Future<void> _loop(int gen) async {
    try {
      // 1) Baz sürüm
      while (_alive(gen) && cursor.value == null) {
        try {
          final r = await _getSync(null);
          if (!_alive(gen)) return;
          _restartFrom((r['version'] as num?)?.toInt() ?? 0, SyncReload.baseline);
        } on _Unauthorized {
          if (await _confirmUnauthorized(gen)) return;
          _fail();
          await _sleep(gen, _nextDelay());
        } catch (e) {
          if (!_alive(gen)) return;
          _fail(e);
          await _sleep(gen, _nextDelay());
        }
      }

      // 2) Akış + yeniden bağlanma (since = imleç)
      while (_alive(gen)) {
        try {
          await _stream(gen);
          if (!_alive(gen)) return;
          _fail(); // akış sunucu tarafından kapandı
        } on _Unauthorized {
          if (await _confirmUnauthorized(gen)) return;
          _fail();
        } catch (e) {
          if (!_alive(gen)) return;
          _fail(e);
        }
        await _sleep(gen, _nextDelay());
      }
    } catch (_) {
      // Beklenmeyen hata döngüyü sessizce bitirir; kullanıcı yeniden start() çağırabilir.
    }
  }

  /// GET /sync[?since=]. 401 -> _Unauthorized, diğer hatalar _Failure.
  Future<Map<String, dynamic>> _getSync(int? since) async {
    final shared = _requestClient?.call();
    final client = shared ?? _newClient();
    try {
      final uri = Uri.parse('$apiBase/sync').replace(queryParameters: since == null ? null : {'since': '$since'});
      final req = http.Request('GET', uri)..headers.addAll(await _headers());
      final resp = await client.send(req).timeout(const Duration(seconds: 15));
      final body = await resp.stream.bytesToString().timeout(const Duration(seconds: 15));
      if (resp.statusCode == 401) throw _Unauthorized();
      if (resp.statusCode != 200) throw _Failure('sync ${resp.statusCode}', retryAfter: _retryAfterOf(resp));
      final j = jsonDecode(body);
      if (j is! Map) throw _Failure('sync gövdesi geçersiz');
      return Map<String, dynamic>.from(j);
    } catch (e) {
      if (e is! _Failure && e is! _Unauthorized) _onRequestError?.call();
      rethrow;
    } finally {
      if (shared == null) _release(client);
    }
  }

  /// Başlangıç ya da RESET: imleç [version] olur (küçülebilir), ekran verisi baştan istenir.
  void _restartFrom(int version, SyncReload why) {
    _epoch++;
    _held.clear();
    cursor.reset(version);
    _touch();
    if (!_reloads.isClosed) _reloads.add(why);
  }

  /// HEARTBEAT ilerideyse kaçan olayları alır. Yanıt gelene kadar akıştan gelen yeni olaylar bekletilir: önce onlar
  /// işlenseydi imleç ilerler, yanıttaki daha eski (kaçmış) olay "yinelenen" sanılıp atılırdı. Yanıt alınamazsa
  /// bekletilenler de atılır ve akış son sürümden yeniden açılır.
  Future<void> _catchUp(int gen) async {
    if (_catching != null) return;
    final me = _catching = Object();
    try {
      while (true) {
        final epoch = _epoch;
        final r = await _getSync(cursor.value);
        if (!_alive(gen) || !identical(_catching, me)) return;
        if (epoch != _epoch) break; // araya RESET girdi: yanıt eski
        final v = (r['version'] as num?)?.toInt();
        if (r['resetRequired'] == true) {
          _restartFrom(v ?? cursor.value ?? 0, SyncReload.reset);
          break;
        }
        final evs = r['events'];
        var got = 0;
        if (evs is List) {
          for (final e in evs) {
            if (e is! Map) continue;
            got++;
            _deliver(SyncEvent.fromJson(Map<String, dynamic>.from(e)));
            if (!_alive(gen)) return;
          }
        }
        if (r['hasMore'] == true && got > 0) continue;
        if (v != null) cursor.raiseTo(v);
        _touch();
        break;
      }
      _catching = null;
      final held = List.of(_held);
      _held.clear();
      held.forEach(_deliver);
    } catch (e) {
      if (!_alive(gen) || !identical(_catching, me)) return;
      _catching = null;
      _held.clear();
      if (e is _Unauthorized && await _confirmUnauthorized(gen)) return;
      _broken = true;
      _breakStream?.call(e is _Failure ? e : _Failure('sync: $e'));
    }
  }

  /// Test için: olayı ağ olmadan akışa verir (sürüm sırası ve bölge süzgeci uygulanır).
  @visibleForTesting
  void debugDeliver(SyncEvent e) => _deliver(e);

  /// Olayı sürüm sırasıyla yayınlar; eski/yinelenen sürümler atılır.
  void _deliver(SyncEvent e) {
    if (!cursor.advance(e.version)) return;
    _touch();
    final zoneFilter = _zoneId;
    final dropped = e.scope == 'ZONE' && zoneFilter != null && e.zoneId != zoneFilter;
    if (!dropped && !_events.isClosed) _events.add(e);
    if (e.type == 'USER_DEACTIVATED') {
      _halt();
      _setStatus(LiveStatus.offline);
      onDeactivated?.call();
    }
  }

  /// Tek bir SSE bağlantısı; kapanana, hata alana veya sessizlik süresi dolana kadar bekler.
  Future<void> _stream(int gen) async {
    final client = _newClient();
    StreamSubscription<String>? sub;
    Timer? watchdog;
    final done = Completer<void>();
    void end(Object error) {
      if (!done.isCompleted) done.completeError(error);
    }

    _breakStream = end;
    _broken = false;
    try {
      final uri = Uri.parse('$apiBase/events').replace(queryParameters: {'since': '${cursor.value ?? 0}'});
      final req = http.Request('GET', uri)..headers.addAll(await _headers(stream: true));
      final resp = await client.send(req).timeout(heartbeatTimeout);
      if (!_alive(gen)) return;
      if (_broken) throw _Failure('eksikler alınamadı');
      if (resp.statusCode == 401) throw _Unauthorized();
      if (resp.statusCode != 200) throw _Failure('events ${resp.statusCode}', retryAfter: _retryAfterOf(resp));

      void arm() {
        watchdog?.cancel();
        watchdog = Timer(heartbeatTimeout, () => end(_Failure('kare gelmedi')));
      }

      arm();
      String? event;
      final dataLines = <String>[];

      void dispatch() {
        final name = event;
        final data = dataLines.join('\n');
        event = null;
        dataLines.clear();
        if (name == null && data.isEmpty) return;
        _onFrame(gen, name ?? 'message', data);
      }

      sub = resp.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
        (line) {
          arm();
          if (!_alive(gen) || _broken) return;
          if (line.isEmpty) {
            dispatch();
          } else if (line.startsWith(':')) {
            // yorum satırı: yalnızca canlılık sinyali
          } else {
            final i = line.indexOf(':');
            final field = i < 0 ? line : line.substring(0, i);
            var value = i < 0 ? '' : line.substring(i + 1);
            if (value.startsWith(' ')) value = value.substring(1);
            if (field == 'event') {
              event = value;
            } else if (field == 'data') {
              dataLines.add(value);
            }
            // id: alanı gerekmiyor; sürüm veri içinde taşınıyor
          }
        },
        onError: end,
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await done.future;
    } finally {
      if (_breakStream == end) _breakStream = null;
      watchdog?.cancel();
      unawaited(sub?.cancel()); // beklenmez: yeniden bağlanma kapanışın bitmesine bağlı değildir
      _release(client);
    }
  }

  void _onFrame(int gen, String name, String data) {
    Map<String, dynamic> j = const {};
    if (data.isNotEmpty) {
      try {
        final d = jsonDecode(data);
        if (d is Map) j = Map<String, dynamic>.from(d);
      } catch (_) {
        return; // bozuk kare: yok say
      }
    }
    switch (name) {
      case 'HELLO':
        _failures = 0;
        _setStatus(LiveStatus.online);
        _touch();
        break;
      case 'HEARTBEAT':
        _touch();
        final v = (j['version'] as num?)?.toInt();
        final last = _lastHeartbeatCatchUp;
        final now = DateTime.now();
        if (v != null &&
            v > (cursor.value ?? 0) &&
            (last == null || now.difference(last) >= heartbeatCatchUpMinInterval)) {
          _lastHeartbeatCatchUp = now;
          unawaited(_catchUp(gen));
        }
        break;
      case 'RESET':
        _restartFrom((j['version'] as num?)?.toInt() ?? cursor.value ?? 0, SyncReload.reset);
        break;
      default:
        if (j.isEmpty) return;
        j.putIfAbsent('type', () => name);
        final e = SyncEvent.fromJson(j);
        _catching != null ? _held.add(e) : _deliver(e);
    }
  }
}

/// Uygulamanın tek canlı senkron örneği.
final LiveSync liveSync = LiveSync(
  apiBase: AppConstants.apiBase,
  token: ApiClient.getToken,
  deviceId: ApiClient.getDeviceId,
  requestClient: () => ApiClient.httpClient,
  onRequestError: ApiClient.renewConnections,
  // Aşırı yükte sunucu geçerli oturuma da 401 dönebilir: /me ile teyit edilmeden oturum kapatılmaz
  verifyUnauthorized: ApiClient.sessionIsInvalid,
)..onUnauthorized = () {
    ApiClient.handleUnauthorized();
  };

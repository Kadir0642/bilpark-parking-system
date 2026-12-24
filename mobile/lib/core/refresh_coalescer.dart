// Canlı olay (SSE) kaynaklı yenilemeleri birleştirir. Her olayda her telefon sunucudan okuma yaparsa yük
// görevli sayısıyla çarpılır; bu sınıf art arda gelen isteği tek çalıştırmaya indirger:
//  - boştayken ilk istek [lead] sonra çalışır (aynı anda gelen birkaç olay tek yenileme olur),
//  - çalışma BİTTİKTEN sonra [window] boyunca yeni istekler biriktirilir, pencere bitince en çok bir kez daha çalışır;
//    yani yavaş sunucuda yenilemeler üst üste binmez,
//  - [canRun] false iken (uygulama arka planda) çalışmaz, istek bekler; [resume] ile yeniden denenir.

import 'dart:async';
import 'api_client.dart';
import 'backoff.dart';

/// Eylem bunu atarsa: yenileme yapılamadı (sunucu yoğun), istek bekliyor sayılır ve en erken [wait] sonra denenir.
class RefreshDeferred implements Exception {
  final Duration wait;
  const RefreshDeferred(this.wait);

  /// Arka plan okuması 503/429 aldıysa atar: 8-16 sn (jitterli) ya da daha uzunsa Retry-After kadar beklenir.
  static void throwIfBusy(ApiException? e) {
    if (e == null || !e.isBusy) return;
    final wait = const Duration(seconds: 8) + randomJitter(const Duration(seconds: 8));
    final after = e.retryAfter;
    throw RefreshDeferred(after != null && after > wait ? after : wait);
  }
}

class RefreshCoalescer {
  final FutureOr<void> Function() action;
  final bool Function()? canRun;
  final Duration lead;
  final Duration window;

  RefreshCoalescer({
    required this.action,
    this.canRun,
    this.lead = const Duration(milliseconds: 400),
    this.window = const Duration(milliseconds: 2500),
  });

  bool _dirty = false;
  bool _disposed = false;
  bool _running = false;
  Timer? _leadTimer;
  Timer? _cooldown;

  /// Bekleyen (henüz çalışmamış) istek var mı?
  bool get pending => _dirty;

  /// Yenileme gerekti. Çok kez çağrılabilir, sonuç en çok pencere başına bir çalıştırmadır.
  /// [now]: boştaysa [lead] beklenmez (ilk yükleme).
  void request({bool now = false}) {
    if (_disposed) return;
    _dirty = true;
    if (now && !_running && _cooldown == null) {
      _leadTimer?.cancel();
      _leadTimer = Timer(Duration.zero, _fire);
    } else {
      resume();
    }
  }

  /// Bağlantı döndü: başarısız denemeden sonra bekleyen istek varsa beklemenin sonu beklenmez.
  void retryNow() {
    if (_disposed || !_dirty || _running) return;
    _cooldown?.cancel();
    _cooldown = null;
    resume();
  }

  /// Çalışma izni geri geldi (uygulama öne geldi, ekran göründü): bekleyen istek varsa hemen planlanır.
  void resume() {
    if (_disposed || !_dirty) return;
    if (_running || _leadTimer != null || _cooldown != null) return;
    _leadTimer = Timer(lead, _fire);
  }

  void _fire() {
    _leadTimer = null;
    if (_disposed || !_dirty) return;
    if (canRun != null && !canRun!()) return; // istek bekler; resume() çalıştırır
    _dirty = false;
    _running = true;
    try {
      final FutureOr<void> r = action();
      if (r is Future<void>) {
        unawaited(r.then((_) => _finished(null), onError: (Object e) => _finished(e)));
      } else {
        _finished(null);
      }
    } catch (e) {
      _finished(e); // yenileme hatası zamanlayıcıyı bozmaz
    }
  }

  void _finished(Object? error) {
    _running = false;
    if (_disposed) return;
    var wait = window;
    if (error is RefreshDeferred) {
      _dirty = true;
      if (error.wait > wait) wait = error.wait;
    }
    _cooldown = Timer(wait, () {
      _cooldown = null;
      _fire();
    });
  }

  void dispose() {
    _disposed = true;
    _leadTimer?.cancel();
    _cooldown?.cancel();
    _leadTimer = null;
    _cooldown = null;
  }
}

/// Aynı okumanın üst üste binmesini önler: biri sürerken gelen çağrı yeni istek açmaz, süren bitince BİR kez daha
/// çalıştırılır (süren istek çağrıdan önceki durumu görmüş olabilir) ve herkes son sonucu alır. Hata herkese iletilir.
class SingleFlight<T> {
  Future<T>? _running;
  bool _again = false;

  Future<T> run(Future<T> Function() body) {
    final r = _running;
    if (r != null) {
      _again = true;
      return r;
    }
    return _running = _loop(body);
  }

  Future<T> _loop(Future<T> Function() body) async {
    try {
      while (true) {
        _again = false;
        final v = await Future<T>.sync(body);
        if (!_again) return v;
      }
    } finally {
      _running = null; // sonuçla aynı adımda: araya giren çağrının isteği kaybolmaz
    }
  }
}

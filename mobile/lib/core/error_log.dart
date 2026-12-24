// Yakalanmayan son hataların telefonda tutulan kısa listesi (Ayarlar > Telefon kayıtları). Sunucuya gitmez.
// Plaka, token ve istek içeriği YAZILMAZ: hata metni yerine hatanın türü ve koddaki yeri saklanır; metin yalnızca
// veri taşımadığı bilinen türlerde (tip ve aralık hataları) eklenir.

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'api_client.dart';
import 'app_info.dart';
import 'durable_store.dart';

class ErrorRecord {
  final DateTime at;
  final String what;
  final String where;
  final String? version;

  ErrorRecord({required this.what, this.where = '', this.version, DateTime? at}) : at = (at ?? DateTime.now()).toUtc();

  Map<String, dynamic> toJson() =>
      {'at': at.toIso8601String(), 'what': what, 'where': where, if (version != null) 'version': version};

  factory ErrorRecord.fromJson(Map<String, dynamic> j) => ErrorRecord(
      at: DateTime.tryParse('${j['at']}'),
      what: j['what'] as String,
      where: (j['where'] as String?) ?? '',
      version: j['version'] as String?);
}

class ErrorLog {
  static const String prefsKey = 'error_log_v1';
  static const int maxItems = 20;
  static const _store = DurableList<ErrorRecord>(prefsKey, fromJson: ErrorRecord.fromJson, toJson: _json);
  static Map<String, dynamic> _json(ErrorRecord e) => e.toJson();

  /// En yeni önce.
  final ValueNotifier<List<ErrorRecord>> items = ValueNotifier(const []);
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    final disk = await _store.read();
    if (disk == null || _loaded) return;
    _loaded = true;
    items.value = [...items.value, ...disk].take(maxItems).toList();
  }

  Future<void> record(Object error, [StackTrace? stack]) => _add(describe(error), locate(stack));

  Future<void> _add(String what, String where) async {
    await load();
    // Her karede yinelenen çizim hatası listeyi doldurmasın
    if (items.value.isNotEmpty && items.value.first.what == what && items.value.first.where == where) return;
    final r = ErrorRecord(what: what, where: where, version: await AppInfo.version());
    items.value = [r, ...items.value].take(maxItems).toList();
    await _store.write(items.value);
  }

  static String describe(Object e) {
    if (e is ApiException) return 'ApiException ${e.statusCode ?? '-'} ${e.code ?? ''}'.trim();
    if (e is TypeError || e is RangeError) return '${e.runtimeType}: $e'.replaceAll('\n', ' ');
    return '${e.runtimeType}';
  }

  /// Yığından uygulamanın kendi koduna ait ilk üç satır (dosya:satır); yoksa ilk satır.
  static String locate(StackTrace? s) {
    if (s == null) return '';
    final lines = s.toString().split('\n').where((l) => l.trim().isNotEmpty).toList();
    final own = lines.where((l) => l.contains('package:bilpark/')).take(3).toList();
    return (own.isEmpty ? lines.take(1) : own).map((l) => l.replaceFirst(RegExp(r'^#\d+\s+'), '').trim()).join('\n');
  }

  /// Uygulama genelinde yakalanmayan hataları bu listeye bağlar (varsayılan davranış da sürer).
  void install() {
    final prev = FlutterError.onError;
    FlutterError.onError = (d) {
      prev?.call(d);
      unawaited(record(d.exception, d.stack));
    };
    PlatformDispatcher.instance.onError = (e, s) {
      debugPrint('Yakalanmayan hata: ${describe(e)}');
      unawaited(record(e, s));
      return true;
    };
    DurableList.onCorrupt = (key) => unawaited(_add('Bozuk kayıt: $key', ''));
  }
}

final ErrorLog errorLog = ErrorLog();

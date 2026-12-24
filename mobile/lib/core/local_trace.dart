// Görevlinin telefonda sildiği ya da listeden kaldırdığı kayıtların izi: "ne vardı, kim, ne zaman kaldırdı".
// Yalnızca bu telefonda durur, sunucuya gitmez; Ayarlar > Telefon kayıtları ekranında görünür.

import 'package:flutter/foundation.dart';
import 'durable_store.dart';

class LocalTrace {
  final DateTime at;
  final String plate;

  /// Ne kaldırıldı, düz Türkçe ("Bekleyen giriş silindi · 09:12 girişi").
  final String text;
  final String? username;

  LocalTrace({required this.plate, required this.text, this.username, DateTime? at}) : at = (at ?? DateTime.now()).toUtc();

  Map<String, dynamic> toJson() =>
      {'at': at.toIso8601String(), 'plate': plate, 'text': text, if (username != null) 'username': username};

  factory LocalTrace.fromJson(Map<String, dynamic> j) => LocalTrace(
      at: DateTime.tryParse('${j['at']}'),
      plate: j['plate'] as String,
      text: j['text'] as String,
      username: j['username'] as String?);
}

class LocalTraceLog {
  static const String prefsKey = 'local_trace_v1';
  static const int maxItems = 100;
  static const _store = DurableList<LocalTrace>(prefsKey, fromJson: LocalTrace.fromJson, toJson: _json);
  static Map<String, dynamic> _json(LocalTrace t) => t.toJson();

  /// En yeni önce.
  final ValueNotifier<List<LocalTrace>> items = ValueNotifier(const []);
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    final disk = await _store.read();
    if (disk == null || _loaded) return;
    _loaded = true;
    items.value = [...items.value, ...disk];
  }

  /// false: iz yazılamadı; çağıran asıl kaydı silmemeli.
  Future<bool> add(LocalTrace t) async {
    await load();
    final before = items.value;
    items.value = [t, ...before].take(maxItems).toList();
    if (await _store.write(items.value)) return true;
    items.value = items.value.where((x) => !identical(x, t)).toList();
    await _store.write(items.value); // sonradan yeniden yazılacak içerik de geri alınmış hâl olsun
    return false;
  }
}

final LocalTraceLog localTrace = LocalTraceLog();

// Telefon hafızasında tutulan küçük JSON listeleri (giriş kuyruğu, gönderilemeyenler, işlem günlüğü, izler).
// Kurallar:
//  - Yazma sonucu yutulmaz: write() false döner, [writeFailed] ekranda uyarıya dönüşür, [retryFailed] yeniden dener.
//  - Okunamayan kayıt sessizce silinmez: ham metin `<anahtar>_bozuk` altına yedeklenir.

import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class DurableList<T> {
  final String key;
  final T Function(Map<String, dynamic>) fromJson;
  final Map<String, dynamic> Function(T) toJson;

  const DurableList(this.key, {required this.fromJson, required this.toJson});

  /// true: en az bir listenin SON hâli diske yazılamadı (uygulama ölürse o kayıtlar kaybolabilir).
  static final ValueNotifier<bool> writeFailed = ValueNotifier(false);
  static final Map<String, String> _failed = {}; // anahtar -> diske yazılamayan son içerik

  /// Bozuk içerik bulununca çağrılır (hata kaydı için; içerik verilmez).
  static void Function(String key)? onCorrupt;

  /// Testte disk hatası taklidi: null değilse gerçek yazmanın yerine çağrılır.
  @visibleForTesting
  static Future<bool> Function(String key, String value)? writeOverride;

  @visibleForTesting
  static void resetForTest() {
    writeOverride = null;
    _failed.clear();
    writeFailed.value = false;
  }

  /// null: hafıza hiç okunamadı (boş liste ile KARIŞTIRILMAMALI; üstüne yazmak veri kaybettirir).
  Future<List<T>?> read() async {
    final SharedPreferences prefs;
    final String? raw;
    try {
      prefs = await SharedPreferences.getInstance();
      raw = prefs.getString(key);
    } catch (_) {
      return null;
    }
    if (raw == null || raw.isEmpty) return [];
    final out = <T>[];
    var bad = false;
    try {
      for (final e in jsonDecode(raw) as List) {
        try {
          out.add(fromJson(Map<String, dynamic>.from(e as Map)));
        } catch (_) {
          bad = true;
        }
      }
    } catch (_) {
      bad = true;
    }
    if (bad) {
      try {
        await prefs.setString('${key}_bozuk', raw);
      } catch (_) {}
      onCorrupt?.call(key);
    }
    return out;
  }

  /// Listenin tamamını yazar. false: diske yazılamadı.
  Future<bool> write(Iterable<T> items) => _write(key, jsonEncode([for (final i in items) toJson(i)]));

  static Future<bool> _write(String key, String value) async {
    bool ok;
    try {
      final o = writeOverride;
      ok = o != null ? await o(key, value) : await (await SharedPreferences.getInstance()).setString(key, value);
    } catch (_) {
      ok = false;
    }
    if (ok) {
      _failed.remove(key);
    } else {
      _failed[key] = value;
    }
    writeFailed.value = _failed.isNotEmpty;
    return ok;
  }

  /// Yazılamayan listeleri yeniden yazmayı dener.
  static Future<void> retryFailed() async {
    for (final e in Map<String, String>.of(_failed).entries) {
      if (_failed[e.key] == e.value) await _write(e.key, e.value);
    }
  }
}

// Sunucunun kesin olarak reddettiği girişler ("gönderilemeyenler"). Kayıt, giriş kuyruğundan çıkmadan ÖNCE buraya
// yazılır ve görevli kapatana (ya da yeniden gönderene) kadar durur; uygulama kapanıp açılsa da kaybolmaz.

import 'package:flutter/foundation.dart';
import 'api_client.dart';
import 'constants.dart';
import 'durable_store.dart';
import 'entry_queue.dart';
import 'format.dart';
import 'local_trace.dart';

class UnsentEntry {
  final PendingEntry entry;
  final int? statusCode;
  final String? code;

  /// Sunucunun mesajı (Türkçe).
  final String message;
  final DateTime failedAt; // UTC

  UnsentEntry({required this.entry, this.statusCode, this.code, required this.message, DateTime? failedAt})
      : failedAt = (failedAt ?? DateTime.now()).toUtc();

  factory UnsentEntry.of(PendingEntry e, ApiException ex) =>
      UnsentEntry(entry: e, statusCode: ex.statusCode, code: ex.code, message: ex.message);

  String get id => entry.requestId;

  /// Araç sunucuda zaten içeride: kaybolan bir kayıt yok.
  bool get alreadyInside => code == 'ALREADY_PARKED';

  /// Aynı kaydı yeniden göndermek bir şeyi değiştirebilir mi? (Yetki sonradan düzelebilir; yanlış plaka, kapalı araç
  /// tipi ya da zaten içeride olan araç düzelmez.)
  bool get canRetry =>
      !alreadyInside &&
      !const {
        'INVALID_PLATE', 'INVALID_COUNTRY_CODE', 'INVALID_REQUEST_ID', //
        'VEHICLE_TYPE_INACTIVE', 'UNKNOWN_VEHICLE_TYPE',
      }.contains(code);

  /// Görevliye gösterilen neden, düz Türkçe.
  String get reason => switch (code) {
        'ALREADY_PARKED' => '$message Yeni giriş açılmadı.',
        'INVALID_PLATE' || 'INVALID_COUNTRY_CODE' => 'Plaka kabul edilmedi. Doğru plakayla yeniden giriş yapın.',
        'VEHICLE_TYPE_INACTIVE' || 'UNKNOWN_VEHICLE_TYPE' => 'Bu araç tipi şu an kapalı. Başka tiple yeniden giriş yapın.',
        _ => statusCode == 403
            ? 'Bu sahada giriş yetkiniz görünmüyor. Yöneticinize sorun.'
            : 'Sistem bu girişi kabul etmedi (${message.replaceFirst(RegExp(r'[.\s]+$'), '')}). “Yeniden gönder”e basın, olmazsa yöneticinize haber verin.',
      };

  Map<String, dynamic> toJson() => {
        'entry': entry.toJson(),
        if (statusCode != null) 'statusCode': statusCode,
        if (code != null) 'code': code,
        'message': message,
        'failedAt': failedAt.toIso8601String(),
      };

  factory UnsentEntry.fromJson(Map<String, dynamic> j) => UnsentEntry(
        entry: PendingEntry.fromJson(Map<String, dynamic>.from(j['entry'] as Map)),
        statusCode: (j['statusCode'] as num?)?.toInt(),
        code: j['code'] as String?,
        message: (j['message'] as String?) ?? '',
        failedAt: DateTime.tryParse('${j['failedAt']}'),
      );
}

class UnsentEntries {
  static const String prefsKey = 'unsent_check_ins_v1';
  static const _store = DurableList<UnsentEntry>(prefsKey, fromJson: UnsentEntry.fromJson, toJson: _json);
  static Map<String, dynamic> _json(UnsentEntry e) => e.toJson();

  /// En yeni önce.
  final ValueNotifier<List<UnsentEntry>> items = ValueNotifier(const []);
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    final disk = await _store.read();
    if (disk == null || _loaded) return;
    _loaded = true;
    final cur = items.value;
    items.value = [...cur, ...disk.where((d) => !cur.any((c) => c.id == d.id))];
  }

  /// Aynı kayıt (requestId) varsa yenisiyle değişir. false: diske yazılamadı, liste eski hâlinde kaldı;
  /// çağıran kaydı kuyruktan SİLMEMELİ.
  Future<bool> add(UnsentEntry e) async {
    await load();
    final old = items.value.where((x) => x.id == e.id).toList();
    items.value = [e, ...items.value.where((x) => x.id != e.id)];
    if (await _store.write(items.value)) return true;
    items.value = [...old, ...items.value.where((x) => x.id != e.id)];
    await _store.write(items.value); // sonradan yeniden yazılacak içerik de geri alınmış hâl olsun
    return false;
  }

  /// Görevli listeden kaldırdı; izi kalır. false: iz yazılamadı, kayıt listede duruyor.
  Future<bool> dismiss(UnsentEntry u, {LocalTraceLog? trace}) async {
    if (!AppConstants.isMine(u.entry.username)) return false;
    final t = u.entry.createdAt.toLocal();
    final traced = await (trace ?? localTrace).add(LocalTrace(
        plate: u.entry.plate,
        text: 'Gönderilemeyen giriş kaldırıldı (giriş ${formatDayMonth(t)} ${formatHm(t)}): ${u.message}',
        username: AppConstants.currentUser));
    if (traced) await remove(u.id);
    return traced;
  }

  Future<void> remove(String id) async {
    await load();
    if (!items.value.any((x) => x.id == id)) return;
    items.value = items.value.where((x) => x.id != id).toList();
    await _store.write(items.value);
  }
}

/// Uygulamanın tek "gönderilemeyenler" listesi.
final UnsentEntries unsentEntries = UnsentEntries();

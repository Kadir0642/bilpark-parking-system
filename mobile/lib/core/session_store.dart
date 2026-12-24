// Uygulama kapanıp açılınca görevlinin kaldığı yerden (internetsiz de) sürdürebilmesi için telefonda tutulan
// asgari bilgi. Token burada DEĞİLDİR, ApiClient'taki yerinde durur; bu kayıt yalnızca o token'ın kime ait olduğunu
// ve hangi sahada çalışıldığını söyler.
//
// Gizlilik: plaka kişisel veridir. Yalnızca kartı çizmeye yeten alanlar yazılır (borç, geçmiş, bölge ayrıntısı
// yazılmaz), aynı gün ve aynı görevli dışında okunmaz; çıkışta, teyitli 401'de, pasife almada ve gün dönümünde silinir.
// Uygulama verisi yedeklemeye kapalıdır (AndroidManifest allowBackup=false).

import 'dart:async';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'constants.dart';

/// Türkiye saatiyle gün ("2026-12-24"). Türkiye yıl boyu UTC+3'tür; telefonun saat dilimine bakılmaz.
String istanbulDay(DateTime t) => t.toUtc().add(const Duration(hours: 3)).toIso8601String().substring(0, 10);

class SessionRecord {
  final String user;
  final String? role;

  /// Sunucunun atadığı bölge (`/me` ile karşılaştırılır); atanmamışsa null.
  final int? assignedZoneId;

  // Açık saha (atanmış ya da görevlinin seçtiği)
  final String streetCode;
  final String streetName;
  final int? zoneId;
  final String? zoneName;

  /// Oturumun açıldığı gün.
  final String day;

  const SessionRecord({
    required this.user,
    this.role,
    this.assignedZoneId,
    required this.streetCode,
    required this.streetName,
    this.zoneId,
    this.zoneName,
    required this.day,
  });

  Map<String, dynamic> toJson() => {
        'user': user,
        'role': ?role,
        'assignedZoneId': ?assignedZoneId,
        'streetCode': streetCode,
        'streetName': streetName,
        'zoneId': ?zoneId,
        'zoneName': ?zoneName,
        'day': day,
      };

  factory SessionRecord.fromJson(Map<String, dynamic> j) => SessionRecord(
        user: j['user'] as String,
        role: j['role'] as String?,
        assignedZoneId: (j['assignedZoneId'] as num?)?.toInt(),
        streetCode: j['streetCode'] as String,
        streetName: j['streetName'] as String,
        zoneId: (j['zoneId'] as num?)?.toInt(),
        zoneName: j['zoneName'] as String?,
        day: j['day'] as String,
      );
}

/// Telefonda saklanan son araç listesi ve doğru olduğu son an.
class SavedList {
  final DateTime asOf;
  final List<Map<String, dynamic>> rows;
  const SavedList(this.asOf, this.rows);
}

class SessionStore {
  SessionStore._();

  static const String recordKey = 'session_v1';
  static const String listKey = 'last_list_v1';
  static const String catalogKey = 'last_catalog_v1'; // tarife ve araç tipleri (kişisel veri içermez)

  /// Açık oturumun kaydı. null iken hiçbir şey yazılmaz: çıkıştan sonra geç kalan bir yazma plakaları geri getirmez.
  static SessionRecord? _current;
  static SessionRecord? get current => _current;

  /// Açılışta: kaldığı yerden sürdürülebilecek oturum; yoksa null (giriş ekranı) ve eski kayıt silinir.
  /// Koşullar: token var, süresi dolmamış, kayıttaki kullanıcıya ait ve oturum bugün (Türkiye) açılmış.
  static Future<SessionRecord?> restore(SharedPreferences prefs, {required String? token, DateTime? now}) async {
    final raw = prefs.getString(recordKey);
    if (raw == null) return null;
    final t = now ?? DateTime.now();
    try {
      final rec = SessionRecord.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (rec.day == istanbulDay(t) && _tokenBelongsTo(token, rec.user, t)) return _current = rec;
    } catch (_) {
      // okunamayan kayıt: giriş ekranı
    }
    await clear();
    return null;
  }

  /// Giriş yapıldı ve saha belli oldu: [AppConstants]'taki kullanıcı için kayıt açar.
  static Future<void> openFor({required String streetCode, required String streetName, int? zoneId, String? zoneName}) async {
    final user = AppConstants.currentUser;
    if (user == null) return;
    await open(SessionRecord(
      user: user,
      role: AppConstants.currentRole,
      assignedZoneId: (AppConstants.assignedZone?['id'] as num?)?.toInt(),
      streetCode: streetCode,
      streetName: streetName,
      zoneId: zoneId,
      zoneName: zoneName,
      day: istanbulDay(DateTime.now()),
    ));
  }

  static Future<void> open(SessionRecord rec) async {
    _current = rec;
    final prefs = await SharedPreferences.getInstance();
    if (!identical(_current, rec)) return;
    await prefs.setString(recordKey, jsonEncode(rec.toJson()));
  }

  /// Oturum bitti: kayıt ve plakalar silinir.
  static Future<void> clear() async {
    _current = null;
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([prefs.remove(recordKey), prefs.remove(listKey), prefs.remove(catalogKey)]);
  }

  /// Oturum bugün mü açıldı? Kayıt yoksa true (gün dönümü yalnızca açık oturumu bitirir).
  static bool isToday(DateTime now) => _current == null || _current!.day == istanbulDay(now);

  // --- Son araç listesi ---

  static const _fields = [
    'id', 'currentPlate', 'side', 'entryTime', 'currentType', 'hasSubscription', 'foreignPlate', 'foreignCountryCode', //
  ];

  static Future<void> saveList(List<Map<String, dynamic>> rows, DateTime asOf) async {
    final rec = _current;
    if (rec == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (!identical(_current, rec)) return;
    await prefs.setString(
        listKey,
        jsonEncode({
          'user': rec.user,
          'street': rec.streetCode,
          'zoneId': rec.zoneId,
          'day': rec.day,
          'asOf': asOf.toUtc().toIso8601String(),
          'rows': [
            for (final r in rows) {for (final f in _fields) f: ?r[f]}
          ],
        }));
  }

  /// Açık oturuma ait saklı liste; başka kullanıcının, sahanın ya da günün listesi okunmaz.
  static Future<SavedList?> loadList() async {
    final rec = _current;
    if (rec == null) return null;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(listKey);
      if (raw == null) return null;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['user'] != rec.user || j['street'] != rec.streetCode || j['zoneId'] != rec.zoneId || j['day'] != rec.day) {
        return null;
      }
      return SavedList(DateTime.parse(j['asOf'] as String).toLocal(), [
        for (final r in j['rows'] as List)
          {
            ...Map<String, dynamic>.from(r as Map),
            'street': rec.streetCode,
            if (rec.zoneId != null) 'zone': {'id': rec.zoneId},
          }
      ]);
    } catch (_) {
      return null;
    }
  }

  // --- Son tarife ve araç tipleri: internetsiz açılışta tahmini ücret ve giriş formu çalışsın ---

  static Future<void> saveCatalog({required Object? tariff, required Object? vehicleTypes}) async {
    final rec = _current;
    if (rec == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (!identical(_current, rec)) return;
    await prefs.setString(catalogKey, jsonEncode({'tariff': tariff, 'vehicleTypes': vehicleTypes}));
  }

  static Future<({Object? tariff, Object? vehicleTypes})?> loadCatalog() async {
    if (_current == null) return null;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(catalogKey);
      if (raw == null) return null;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return (tariff: j['tariff'], vehicleTypes: j['vehicleTypes']);
    } catch (_) {
      return null;
    }
  }

  // --- Token ---

  /// İmza doğrulanmaz (onu sunucu yapar); yalnızca sahibi ve süresi okunur. Okunamayan token'la oturum sürdürülmez.
  static bool _tokenBelongsTo(String? token, String user, DateTime now) {
    final parts = token?.split('.');
    if (parts == null || parts.length != 3) return false;
    final claims = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1])))) as Map;
    final exp = claims['exp'];
    return claims['sub'] == user && exp is num && now.millisecondsSinceEpoch < exp * 1000;
  }
}

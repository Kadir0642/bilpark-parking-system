// Canlı olay zarfı ve akış imleci. Ağ ve arayüz içermez; hem taşıma (live_sync.dart) hem depo (spot_store.dart)
// bunları kullanır. Sözleşme: docs/api-canli-senkron.md.

/// Sunucudan gelen tek olay (zarf). Hepsi ayrıştırılmış JSON'dan üretilir.
class SyncEvent {
  final int version;
  final String type;
  final String? scope;
  final int? zoneId;
  final String? street;
  final int? targetUserId;
  final DateTime? at;
  final Map<String, dynamic> payload;

  const SyncEvent({
    required this.version,
    required this.type,
    this.scope,
    this.zoneId,
    this.street,
    this.targetUserId,
    this.at,
    this.payload = const {},
  });

  factory SyncEvent.fromJson(Map<String, dynamic> j) => SyncEvent(
        version: (j['version'] as num?)?.toInt() ?? 0,
        type: (j['type'] as String?) ?? '',
        scope: j['scope'] as String?,
        zoneId: (j['zoneId'] as num?)?.toInt(),
        street: j['street'] as String?,
        targetUserId: (j['targetUserId'] as num?)?.toInt(),
        at: j['at'] is String ? DateTime.tryParse(j['at'] as String) : null,
        payload: j['payload'] is Map ? Map<String, dynamic>.from(j['payload'] as Map) : const {},
      );
}

/// Sözleşmedeki `C`: işlenen son olay sürümü. Tek kopyası vardır; taşıma ve depo aynı nesneyi paylaşır.
class SyncCursor {
  int? _value;

  /// null: başlangıç sürümü henüz alınmadı.
  int? get value => _value;

  /// Olay işlenecekse true (ve imleç ilerler); yinelenen ya da eski olayda false.
  bool advance(int version) {
    if (version <= (_value ?? 0)) return false;
    _value = version;
    return true;
  }

  /// `C = max(C, version)`
  void raiseTo(int version) {
    if (version > (_value ?? 0)) _value = version;
  }

  /// Başlangıç ve RESET: değer küçülebilir. null: oturum baştan başlıyor.
  void reset(int? version) => _value = version;
}

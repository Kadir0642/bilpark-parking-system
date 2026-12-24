import 'package:material_ui/material_ui.dart';
import 'settings_screen.dart';
import '../core/api_client.dart';
import '../core/constants.dart';
import '../core/format.dart';
import '../core/live_sync.dart';
import '../core/refresh_coalescer.dart';
import '../core/spot_events.dart';
import '../core/spot_list.dart';
import '../core/tariff.dart';
import '../core/vehicle_types.dart';
import '../core/theme.dart';
import '../widgets/bp_header.dart';
import '../widgets/connection_banner.dart';
import '../widgets/license_banner.dart';

class DashboardScreen extends StatefulWidget {
  final String streetCode; // sunucudaki cadde kodu
  final String streetName; // görünen cadde adı
  final int? zoneId;
  final String? zoneName;
  final VoidCallback? onOpenStreet;
  final VoidCallback? onScanPlate;
  final VoidCallback? onManualEntry;

  const DashboardScreen({
    super.key,
    required this.streetCode,
    required this.streetName,
    this.zoneId,
    this.zoneName,
    this.onOpenStreet,
    this.onScanPlate,
    this.onManualEntry,
  });

  @override
  State<DashboardScreen> createState() => DashboardScreenState();
}

class _Summary {
  double collected = 0;
  double cash = 0;
  double pos = 0;
  int paidCount = 0;
  int runawayCount = 0;
  int subscriptionExits = 0;
}

class DashboardScreenState extends State<DashboardScreen> {
  int activeVehicleCount = 0;
  int leftCount = 0;
  int rightCount = 0;
  int subscriberCount = 0;
  _Summary? _summary;

  String get _title => zoneTitle(widget.streetName, widget.zoneName);

  @override
  void initState() {
    super.initState();
    refresh(vehicleTypes: false); // araç tiplerini açılışta MainContainer yükler
  }

  /// Son bilinen içerideki araçlar (sayılar buradan hesaplanır; canlı olaylar buna doğrudan uygulanır).
  List<dynamic> _spots = const [];
  final SpotFetchGuard _guard = SpotFetchGuard();
  final SingleFlight<void> _statsFlight = SingleFlight(), _summaryFlight = SingleFlight();

  /// Son [refresh] çağrısının hatası (başarılıysa null).
  ApiException? lastFetchError;

  /// [spots]: araç sayıları (GET /parking/filter), [summary]: vardiya özeti (GET /parking/history),
  /// [vehicleTypes]: araç tipi listesi. Canlı olay tazelemeleri yalnızca gerekeni ister; ekrana dönüşte
  /// hepsi tazelenir. [background]: canlı olay kaynaklı; sunucu yoğunken yeniden denenmez.
  Future<void> refresh({bool spots = true, bool summary = true, bool vehicleTypes = true, bool background = false}) async {
    ApiException? error;
    // Bağlantı durumunu canlı senkron bandı gösterir; sayılar son değerde kalır
    Future<void> quiet(Future<void> f) => f.then((_) {}, onError: (Object e) {
          if (e is! ApiException) throw e;
          error = e;
        });
    await Future.wait([
      if (spots) quiet(_statsFlight.run(() => _fetchStats(background))),
      if (summary) quiet(_summaryFlight.run(() => _fetchSummary(background))),
      if (vehicleTypes) VehicleTypeStore.load(),
    ]);
    lastFetchError = error;
  }

  /// Canlı araç olayını sayılara doğrudan uygular (ağ yok). Değişiklik olduysa true.
  bool applyEvent(SyncEvent e) {
    _guard.record(e); // uçuştaki GET /parking/filter yanıtına da uygulanır
    final next = applyVehicleEvent(_spots, e);
    if (identical(next, _spots)) return false;
    if (mounted) setState(() => _setSpots(next));
    return true;
  }

  void _setSpots(List<dynamic> list) {
    _spots = list;
    activeVehicleCount = list.length;
    leftCount = list.where((s) => s['side'] == 'LEFT' || s['side'] == null).length;
    rightCount = list.where((s) => s['side'] == 'RIGHT').length;
    subscriberCount = list.where((s) => s['hasSubscription'] == true).length;
  }

  Future<void> _fetchStats(bool background) async {
    if (!mounted) return;
    final id = _guard.begin();
    try {
      var list = await fetchSpotList(widget.streetCode, background: background);
      if (!mounted) return;
      // Görevli yalnızca kendi bölgesini görür (harita ekranıyla aynı süzme)
      if (widget.zoneId != null) {
        list = list.where((s) => s['zone'] != null && s['zone']['id'] == widget.zoneId).toList();
      }
      list = _guard.finish(id, list); // çekme sırasında gelen çıkış/giriş olayları yanıta yeniden uygulanır
      setState(() => _setSpots(list));
    } finally {
      _guard.cancel(id); // finish çağrıldıysa etkisiz; hata yolunda kayıt birikmesin
    }
  }

  /// Vardiya özeti, mevcut geçmiş uç noktasından bugünün kayıtlarıyla hesaplanır (yeni API çağrısı yok).
  /// Alınamazsa kartlarda "-" görünür.
  Future<void> _fetchSummary(bool background) async {
    if (!mounted) return;
    final data = await ApiClient.get('/parking/history', query: {'street': widget.streetCode}, background: background);
    if (!mounted) return;
    final now = DateTime.now();
    final user = AppConstants.currentUser;
    final s = _Summary();
    for (final r in (data is List ? data : const [])) {
      if (r is! Map) continue;
      final z = r['zone'];
      if (widget.zoneId != null && z is Map && z['id'] != widget.zoneId) continue;
      final who = r['collectedByUsername'];
      if (user != null && who is String && who != user) continue;
      final t = DateTime.tryParse('${r['exitTime'] ?? r['entryTime']}')?.toLocal();
      if (t == null || t.year != now.year || t.month != now.month || t.day != now.day) continue;
      final fee = r['fee'] is num ? (r['fee'] as num).toDouble() : 0.0;
      if (r['status'] == 'RUNAWAY') {
        s.runawayCount++;
      } else if (r['status'] == 'PAID') {
        s.paidCount++;
        s.collected += fee;
        switch (r['paymentMethod']) {
          case 'CASH':
            s.cash += fee;
          case 'POS':
            s.pos += fee;
          case 'SUBSCRIPTION':
            s.subscriptionExits++;
        }
      }
    }
    setState(() => _summary = s);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.bp;
    final user = AppConstants.currentUser;
    return ColoredBox(
      color: c.bg,
      child: Column(
        children: [
          BpHeader(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const LiveConnectionBanner(),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(_title, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
                          if (user != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text('Görevli: $user', style: TextStyle(fontSize: 14, color: c.text2)),
                            ),
                        ],
                      ),
                    ),
                    IconButton.outlined(
                      tooltip: 'Ayarlar',
                      icon: const Icon(Icons.settings_outlined),
                      style: IconButton.styleFrom(
                        minimumSize: const Size(BpSize.tap, BpSize.tap),
                        side: BorderSide(color: c.border),
                        backgroundColor: c.surface,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(BpSize.rMd)),
                      ),
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => SettingsScreen(street: widget.streetName, zoneName: widget.zoneName),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: refresh,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(BpSize.screenPad),
                children: [
                  _vehicleCard(c),
                  const SizedBox(height: 16),
                  _tariffCard(c),
                  const SizedBox(height: 16),
                  _summaryCard(c),
                ],
              ),
            ),
          ),
          // Eylem çubuğu listenin dışında sabit durur: küçük ekranda kaydırmadan "Elle ekle" erişilebilir
          Container(
            padding: const EdgeInsets.fromLTRB(BpSize.screenPad, 12, BpSize.screenPad, 12),
            decoration: BoxDecoration(color: c.surface, border: Border(top: BorderSide(color: c.border))),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ReadOnlyGate(
                  builder: (_, ro) => Row(
                    children: [
                      Expanded(child: _actionButton(Icons.photo_camera_outlined, 'Plaka tara', ro ? null : widget.onScanPlate)),
                      const SizedBox(width: 10),
                      Expanded(child: _actionButton(Icons.add, 'Elle ekle', ro ? null : widget.onManualEntry)),
                    ],
                  ),
                ),
                const ReadOnlyNote(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _vehicleCard(BilParkColors c) {
    return Material(
      color: c.primary,
      borderRadius: BorderRadius.circular(BpSize.rLg),
      child: InkWell(
        borderRadius: BorderRadius.circular(BpSize.rLg),
        onTap: widget.onOpenStreet,
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Sahadaki araç', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: c.onPrimary)),
                    Text('$activeVehicleCount',
                        style: TextStyle(fontSize: 48, fontWeight: FontWeight.w800, height: 1.1, color: c.onPrimary)),
                    Text(
                      'Sol $leftCount · Sağ $rightCount${subscriberCount > 0 ? ' · $subscriberCount abone' : ''}',
                      style: TextStyle(fontSize: 14, color: c.onPrimary),
                    ),
                  ],
                ),
              ),
              Container(
                height: BpSize.tap,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(BpSize.rMd)),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Caddeyi aç', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.primary)),
                    const SizedBox(width: 6),
                    Icon(Icons.arrow_forward, size: 20, color: c.primary),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Güncel tarife özeti; TARIFF_UPDATED olayında anında yenilenir.
  Widget _tariffCard(BilParkColors c) {
    return ValueListenableBuilder<Tariff?>(
      valueListenable: TariffStore.current,
      builder: (_, t, _) {
        if (t == null) return const SizedBox.shrink();
        String line(Tariff x, TariffTypePrice p) =>
            '${p.info.displayName}: İlk saat ${formatMoney(x.firstHour(p.code))} · sonraki ${formatMoney(x.extraHour(p.code))}';
        final end = t.paidEnd == '00:00' ? '24:00' : t.paidEnd;
        final up = t.upcoming;
        final from = up?.effectiveFrom;
        return Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: c.surface,
            border: Border.all(color: c.border),
            borderRadius: BorderRadius.circular(BpSize.rLg),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Güncel tarife', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              for (final p in t.enabledTypes) ...[
                Text(line(t, p), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
              ],
              const SizedBox(height: 6),
              Text('İlk ${t.freeMinutes} dk ücretsiz · ücretli ${t.paidStart}–$end',
                  style: TextStyle(fontSize: 14, color: c.text2)),
              if (up != null && from != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: c.warningSoft, borderRadius: BorderRadius.circular(BpSize.rSm)),
                  child: Text(
                    '${formatDayMonth(from)} ${formatHm(from)} itibarıyla yeni tarife: '
                    '${up.enabledTypes.map((p) => '${p.info.displayName} ${formatMoney(up.firstHour(p.code))}/${formatMoney(up.extraHour(p.code))}').join(' · ')}',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.onWarningSoft),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _summaryCard(BilParkColors c) {
    final s = _summary;
    String money(double? v) => s == null ? '-' : formatMoney(v ?? 0);
    String count(int? v) => s == null ? '-' : '$v';
    Widget tile(String label, String value, {Color? bg, Color? fg, Color? valueColor}) {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: bg ?? c.surface2, borderRadius: BorderRadius.circular(BpSize.rMd)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: fg ?? c.text2)),
            // Uzun tutar tek satırda kalsın: sığmazsa küçülür
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(value,
                  maxLines: 1, style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: valueColor ?? fg ?? c.text)),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(BpSize.rLg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              const Text('Vardiya özeti', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              Text('bugün', style: TextStyle(fontSize: 13, color: c.text2)),
            ],
          ),
          const SizedBox(height: 12),
          // Sabit oranlı ızgara yerine doğal yükseklikli iki satır: yazı büyütülse de taşmaz
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: tile('Tahsil edilen', money(s?.collected))),
                const SizedBox(width: 10),
                Expanded(child: tile('İşlem', count(s?.paidCount))),
              ],
            ),
          ),
          const SizedBox(height: 10),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: tile('Kaçak', count(s?.runawayCount), valueColor: c.danger)),
                const SizedBox(width: 10),
                Expanded(child: tile('Teslim edilecek nakit', money(s?.cash), bg: c.successSoft, fg: c.onSuccessSoft)),
              ],
            ),
          ),
          if (s != null) ...[
            const SizedBox(height: 12),
            Text('Nakit ${formatMoney(s.cash)} · POS ${formatMoney(s.pos)} · Abonelik ${s.subscriptionExits} çıkış',
                style: TextStyle(fontSize: 14, color: c.text2)),
          ] else ...[
            const SizedBox(height: 12),
            Text('Özet yüklenemedi. Yenilemek için aşağı çekin.', style: TextStyle(fontSize: 14, color: c.text2)),
          ],
        ],
      ),
    );
  }

  Widget _actionButton(IconData icon, String label, VoidCallback? onTap) {
    return SizedBox(
      height: 64,
      child: OutlinedButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 24),
        label: Text(label, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
      ),
    );
  }
}

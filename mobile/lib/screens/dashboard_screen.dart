import 'package:material_ui/material_ui.dart';
import 'settings_screen.dart';
import '../core/api_client.dart';
import '../core/constants.dart';
import '../core/format.dart';
import '../core/refresh_coalescer.dart';
import '../core/shift_summary.dart';
import '../core/spot_store.dart';
import '../core/street_feed.dart';
import '../core/tariff.dart';
import '../core/vehicle_types.dart';
import '../core/theme.dart';
import '../widgets/bp_header.dart';
import '../widgets/connection_banner.dart';
import '../widgets/license_banner.dart';
import '../widgets/stale_list_note.dart';

class DashboardScreen extends StatefulWidget {
  /// İçerideki araçlar (sayılar buradan).
  final StreetFeed feed;
  final String streetCode; // sunucudaki cadde kodu
  final String streetName; // görünen cadde adı
  final int? zoneId;
  final String? zoneName;
  final VoidCallback? onOpenStreet;
  final VoidCallback? onScanPlate;
  final VoidCallback? onManualEntry;

  /// "Ben değilim": görevli adının yanındaki düğme; null ise gösterilmez.
  final VoidCallback? onNotMe;
  final bool leaving;

  const DashboardScreen({
    super.key,
    required this.feed,
    required this.streetCode,
    required this.streetName,
    this.zoneId,
    this.zoneName,
    this.onOpenStreet,
    this.onScanPlate,
    this.onManualEntry,
    this.onNotMe,
    this.leaving = false,
  });

  @override
  State<DashboardScreen> createState() => DashboardScreenState();
}

class DashboardScreenState extends State<DashboardScreen> {
  ShiftSummary? _summary;
  final ShiftSummaryLoader _loader = ShiftSummaryLoader();
  final SingleFlight<void> _flight = SingleFlight();

  String get _title => zoneTitle(widget.streetName, widget.zoneName);

  /// Vardiya özeti. Hata döner; alınamazsa son bilinen rakamlar kalır, hiç alınamadıysa kartlarda "-" görünür.
  /// İlk yüklemeyi ve olay sonrası tazelemeyi MainContainer ister. [background]: sunucu yoğunken yinelenmez.
  Future<ApiException?> refreshSummary({bool background = false}) async {
    try {
      await _flight.run(() async {
        if (!mounted) return;
        final s = await _loader.load(
            street: widget.streetCode, zoneId: widget.zoneId, user: AppConstants.currentUser, background: background);
        if (mounted) setState(() => _summary = s);
      });
      return null;
    } on ApiException catch (e) {
      return e;
    }
  }

  /// Görevli ekranı aşağı çekti: her şey sunucudan tazelenir.
  Future<void> _pull() => Future.wait([widget.feed.refresh(), refreshSummary(), VehicleTypeStore.load()]);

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
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 4,
                              children: [
                                Text.rich(
                                  TextSpan(children: [
                                    const TextSpan(text: 'Görevli: '),
                                    TextSpan(
                                        text: user, style: TextStyle(fontWeight: FontWeight.w700, color: c.text)),
                                  ]),
                                  style: TextStyle(fontSize: 16, color: c.text2),
                                ),
                                if (widget.onNotMe != null)
                                  TextButton(
                                    onPressed: widget.leaving ? null : widget.onNotMe,
                                    child: Text(widget.leaving ? 'Çıkılıyor…' : 'Ben değilim'),
                                  ),
                              ],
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
              onRefresh: _pull,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(BpSize.screenPad),
                children: [
                  StaleListNote(feed: widget.feed, padding: const EdgeInsets.only(bottom: 12)),
                  // Araç giriş çıkışında yalnızca bu kart yeniden çizilir
                  ListenableBuilder(
                    listenable: Listenable.merge([widget.feed.rows, widget.feed.known]),
                    builder: (_, _) => _vehicleCard(c),
                  ),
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
    final spots = widget.feed.rows.value;
    final known = widget.feed.known.value; // liste hiç alınamadıysa "0 araç" demek yanlış olur
    int count(bool Function(SpotRow) test) => spots.where(test).length;
    final right = count((s) => s['side'] == 'RIGHT'), subs = count((s) => s['hasSubscription'] == true);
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
                    Text(known ? '${spots.length}' : '-',
                        style: TextStyle(fontSize: 48, fontWeight: FontWeight.w800, height: 1.1, color: c.onPrimary)),
                    Text(
                      known
                          ? 'Sol ${spots.length - right} · Sağ $right${subs > 0 ? ' · $subs abone' : ''}'
                          : 'Liste henüz alınamadı',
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
            if (s.maybeIncomplete) ...[
              const SizedBox(height: 8),
              Text('Bu rakamlar eksik olabilir: yalnızca caddenin son ${ShiftSummary.historyLimit} kaydına bakıldı.',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: c.text)),
            ],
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

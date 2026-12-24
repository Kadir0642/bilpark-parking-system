import 'dart:async';
import 'dart:math';
import 'package:material_ui/material_ui.dart';
import '../core/api_client.dart';
import '../core/constants.dart';
import '../core/entry_queue.dart';
import '../core/exit_journal.dart';
import '../core/format.dart';
import '../core/license.dart';
import '../core/live_sync.dart';
import '../core/plate.dart';
import '../core/refresh_coalescer.dart';
import '../core/spot_events.dart';
import '../core/spot_list.dart';
import '../core/tariff.dart';
import '../core/theme.dart';
import '../core/vehicle_types.dart';
import '../widgets/attention_bar.dart';
import '../widgets/bp_header.dart';
import '../widgets/bp_snack.dart';
import '../widgets/connection_banner.dart';
import '../widgets/debt_alert.dart';
import '../widgets/entry_sheet.dart';
import '../widgets/license_banner.dart';
import '../widgets/plate_badge.dart';
import '../widgets/search_field.dart';
import '../widgets/status_badge.dart';
import 'plate_scanner_screen.dart';
import 'vehicle_detail_screen.dart';

class ParkingMapScreen extends StatefulWidget {
  /// Sunucudaki cadde kodu (TEVFIK_BEY ...)
  final String streetCode;

  /// Görünen ad ("Tevfik Bey Caddesi")
  final String streetName;
  final int? zoneId;
  final String? zoneName;

  const ParkingMapScreen({super.key, required this.streetCode, required this.streetName, this.zoneId, this.zoneName});

  @override
  State<ParkingMapScreen> createState() => ParkingMapScreenState();
}

class ParkingMapScreenState extends State<ParkingMapScreen> with AutomaticKeepAliveClientMixin {
  static const Duration _longStay = Duration(hours: 3);

  List<dynamic> activeVehicles = [];
  Timer? _clock; // kart sürelerini yerelde yeniler (ağ yok)
  Timer? _pendingTick; // geri alma geri sayımı
  // Kendi işlemlerimizin (giriş, çıkış, kuyruktan gönderim) yenilemeleri: art arda gelenler en çok 1,5 sn
  // aralıkla tek GET /parking/filter olur (kuyruk boşalırken her kayıt için ayrı istek gitmez).
  late final RefreshCoalescer _refresher = RefreshCoalescer(
      action: () async {
        await fetchActiveVehicles(background: true);
        RefreshDeferred.throwIfBusy(lastFetchError);
      },
      lead: const Duration(milliseconds: 300),
      window: const Duration(milliseconds: 1500));
  final SpotFetchGuard _guard = SpotFetchGuard();
  final SingleFlight<void> _flight = SingleFlight(); // liste okumaları üst üste binmez

  /// Son liste okumasının hatası (başarılıysa null).
  ApiException? lastFetchError;
  /// Testlerde sahte saat için (üretimde DateTime.now).
  @visibleForTesting
  static DateTime Function() clockNow = DateTime.now;
  DateTime? _lastFetch; // son GET /parking/filter başlangıcı (aynı anda gelen yinelenen yenilemeyi atlamak için)
  StreamSubscription<EntrySendResult>? _queueSub;
  StreamSubscription<ExitEvent>? _exitSub;
  final GlobalKey _actionsKey = GlobalKey(); // alttaki düğme sütunu: bildirimler bunun üstünde kalır

  final TextEditingController _search = TextEditingController();
  bool _sortLongest = false;
  bool _hideSubscribers = false;

  String get _backendStreetEnum => widget.streetCode;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    fetchActiveVehicles();
    // Veri yalnızca olay gelince yenilenir; bu zamanlayıcı sadece süreleri yeniden çizer
    _clock = Timer.periodic(const Duration(seconds: 30), (t) {
      if (mounted) setState(() {});
    });
    // Canlı olaylar (SSE) ve yeniden yükleme istekleri MainContainer'dan gelir: tek yerde birleştirilir,
    // yalnızca görünen ekran yenilenir (applyEvent / fetchActiveVehicles).
    TariffStore.current.addListener(_onTariff);
    _queueSub = entryQueue.results.listen(_onQueueResult);
    entryQueue.items.addListener(_onPendingWork);
    _exitSub = exitJournal.events.listen(_onExitEvent);
    exitJournal.items.addListener(_onPendingWork);
  }

  void _onPendingWork() {
    if (mounted) setState(() {});
  }

  void _onTariff() {
    if (mounted) setState(() {});
  }

  /// Canlı araç olayını listeye doğrudan uygular (ağ yok): çıkan/kaçan araç silinir, giren araç eklenir.
  /// Bu bölgenin olayı değilse hiçbir şey yapmaz. Değişiklik olduysa true.
  bool applyEvent(SyncEvent e) {
    final mine = widget.zoneId != null ? e.zoneId == widget.zoneId : e.street == widget.streetCode;
    if (!mine) return false;
    _guard.record(e); // uçuştaki GET /parking/filter yanıtına da uygulanır
    final next = applyVehicleEvent(activeVehicles, e);
    if (identical(next, activeVehicles)) return false;
    if (mounted) setState(() => activeVehicles = next);
    return true;
  }

  /// Yenilemeyi ~300 ms geciktirir; art arda gelen tetikler tek GET /parking/filter olur.
  void scheduleRefresh() {
    if (!mounted) return;
    _refresher.request();
  }

  @override
  void dispose() {
    _refresher.dispose();
    _queueSub?.cancel();
    entryQueue.items.removeListener(_onPendingWork);
    _exitSub?.cancel();
    exitJournal.items.removeListener(_onPendingWork);
    TariffStore.current.removeListener(_onTariff);
    _clock?.cancel();
    _pendingTick?.cancel();
    _search.dispose();
    // Bekleyen ödeme/kaçak bu ekrana bağlı değildir: exitJournal geri alma süresini kendisi yürütür ve gönderir.
    super.dispose();
  }

  // --- API İŞLEMLERİ ---
  /// [minAge]: son çekme bundan yeniyse sunucuya gitmez (kendi işlemimizin yenilemesi ile olay yenilemesi çakışınca).
  /// Dönüş: istek gerçekten yapıldı mı (false: [minAge] yüzünden atlandı; çağıran isterse yeniden zamanlar).
  /// [background]: canlı olay kaynaklı tazeleme; sunucu yoğunken yeniden denenmez.
  Future<bool> fetchActiveVehicles({bool userTriggered = false, Duration? minAge, bool background = false}) async {
    final last = _lastFetch;
    if (minAge != null && last != null && clockNow().difference(last) < minAge) return false;
    try {
      await _flight.run(() => _fetchOnce(background));
      lastFetchError = null;
    } on ApiException catch (e) {
      lastFetchError = e;
      // Bağlantı durumunu canlı senkron bandı gösterir; yalnızca kullanıcı işleminden sonraki hata bildirilir
      if (userTriggered && mounted && !e.isUnauthorized) {
        _showSnack('Liste yenilenemedi: ${e.message}', tone: BadgeTone.danger);
      }
    }
    return true;
  }

  Future<void> _fetchOnce(bool background) async {
    if (!mounted) return;
    _lastFetch = clockNow();
    final id = _guard.begin();
    try {
      var list = await fetchSpotList(_backendStreetEnum, background: background);
      if (!mounted) return;
      if (widget.zoneId != null) {
        list = list.where((spot) => spot['zone'] != null && spot['zone']['id'] == widget.zoneId).toList();
      }
      // Çekme sırasında gelen çıkış/giriş olayları yanıta yeniden uygulanır (çıkan araç canlanmasın)
      final reconciled = _guard.finish(id, list);
      setState(() => activeVehicles = reconciled);
    } finally {
      _guard.cancel(id);
    }
  }

  void _showSnack(String msg, {BadgeTone? tone, Duration duration = const Duration(seconds: 4), SnackBarAction? action}) {
    if (!mounted) return;
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    // Floating + alt boşluk: bildirim "+" / "Plaka tara" düğmelerinin üstünde durur, dokunuşları yutmaz
    final box = _actionsKey.currentContext?.findRenderObject();
    final h = box is RenderBox && box.hasSize ? box.size.height : 60.0;
    m.showSnackBar(bpSnackBar(context, msg,
        tone: tone,
        duration: duration,
        action: action,
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.fromLTRB(12, 0, 12, h + 12 + 8)));
  }

  // CHECK-IN "SIDE" (YÖN) İSTER
  Future<void> checkInVehicle(String plate, String type, String side,
      {bool foreign = false, String? countryCode}) async {
    // Her giriş istemci UUID'si taşır: istek sunucuya ulaşıp yanıt kaybolsa da tekrar gönderim çift kayıt açmaz
    final entry = PendingEntry(
      requestId: newRequestId(),
      plate: plate,
      street: _backendStreetEnum,
      type: type,
      side: side, // 'LEFT' veya 'RIGHT' olarak Backend'e gidiyor!
      zoneId: widget.zoneId,
      username: AppConstants.currentUser,
      foreign: foreign,
      foreignCountryCode: countryCode,
    );
    if (entryQueue.contains(entry.plate)) {
      _showSnack('${entry.plate} zaten beklemede.', tone: BadgeTone.danger);
      return;
    }
    // Çevrimdışıysa ya da önde bekleyen kayıt varsa sıra bozulmasın diye doğrudan kuyruğa
    if (liveSync.status.value == LiveStatus.offline || entryQueue.hasEntriesAhead) {
      if (await entryQueue.enqueue(entry)) {
        _queuedSnack(entry.plate);
        // Zamanlanmış bir bekleme (503 sonrası) varsa ona uyulur, yoksa hemen başlanır
        entryQueue.flushLater(maxJitter: Duration.zero);
      } else {
        _showSnack('${entry.plate} zaten beklemede.', tone: BadgeTone.danger);
      }
      return;
    }
    // Önce diske yazılır, sonra gönderilir. Geçici hatada AYNI requestId ile kuyrukta kalır: istek ulaşmışsa
    // sunucu tekrarı çift kayıt yapmaz.
    final r = await entryQueue.submit(entry);
    switch (r.kind) {
      case DirectKind.sent:
        _showSnack('${entry.plate} sokağa eklendi.', tone: BadgeTone.success);
        scheduleRefresh();
        _warnDebt(entry.plate, r.body);
      case DirectKind.queued:
        if (r.error!.isUnauthorized) return; // giriş ekranına dönülüyor; kayıt yeniden girişte gönderilir
        _queuedSnack(entry.plate, readOnly: r.error!.isReadOnly);
      case DirectKind.duplicate:
        _showSnack('${entry.plate} zaten beklemede.', tone: BadgeTone.danger);
      case DirectKind.rejected:
        final e = r.error!;
        // 409 ALREADY_PARKED / 400 INVALID_PLATE: sunucunun mesajı olduğu gibi gösterilir
        _showSnack(e.message, tone: BadgeTone.danger, duration: const Duration(seconds: 6));
        if (e.code == 'ALREADY_PARKED') scheduleRefresh();
        // Tip tarifede pasifleşmiş/bilinmiyor: liste tazelenir, görevli güncel seçeneklerle tekrar dener
        if (e.code == 'VEHICLE_TYPE_INACTIVE' || e.code == 'UNKNOWN_VEHICLE_TYPE') VehicleTypeStore.load();
    }
  }

  void _queuedSnack(String plate, {bool readOnly = false}) {
    if (!entryQueue.stored) {
      _showSnack('$plate telefona yazılamadı. Gönderilene kadar uygulamayı açık tutun.',
          duration: const Duration(seconds: 10));
    } else if (readOnly) {
      _showSnack('$plate beklemede. Lisans yenilenince gönderilecek.');
    } else {
      _showSnack('$plate bağlantı gelince gönderilecek (beklemede).');
    }
  }

  /// Giriş yapıldıktan sonra: ödenmemiş kaçak borcu varsa engellemeyen uyarı.
  void _warnDebt(String plate, dynamic body) {
    final debt = body is Map ? body['accumulatedDebt'] : null;
    if (debt is num && debt > 0 && mounted) showDebtAlert(context, plate, debt);
  }

  /// Kuyruktan giden kayıtların sonucu (bağlantı gelince arka planda gönderilenler).
  void _onQueueResult(EntrySendResult r) {
    if (!mounted) return;
    final plate = r.entry.plate;
    final mine = r.entry.street == _backendStreetEnum && r.entry.zoneId == widget.zoneId;
    switch (r.kind) {
      case EntryResultKind.sent:
        if (!mine) return;
        _showSnack('$plate sokağa eklendi.', tone: BadgeTone.success);
        scheduleRefresh();
        _warnDebt(plate, r.body);
      case EntryResultKind.conflict || EntryResultKind.rejected:
        // Kayıt "gönderilemeyenler" listesinde duruyor ve üstteki bantta görünüyor (hangi caddede olursa olsun)
        _showSnack('$plate girişi sisteme geçmedi. Üstteki sarı banda dokunun.', duration: const Duration(seconds: 7));
        if (mine) scheduleRefresh();
    }
  }

  // --- GERİ ALINABİLİR İŞLEMLER (Ödeme Al / Kaçtı) ---
  /// Tarifeden canlı tahmin; tarife yoksa null.
  double? _estimate(String type, DateTime entry) {
    final t = TariffStore.current.value;
    return t == null ? null : estimateFee(t, type, entry, DateTime.now()).fee;
  }

  /// Detay sayfasında yöntem seçilip "Ödemeyi al" basıldığında: sayfa onay özetidir, ayrı diyalog yoktur.
  /// [amount] detay sayfasının gösterdiği sunucu tutarıdır (abonelikte 0).
  void _payFromDetail(dynamic vehicle, String method, double amount) {
    if (mounted) _schedule(vehicle, ExitKind.checkOut, method, amount);
  }

  Future<void> _requestRunaway(dynamic vehicle) async {
    final String plate = vehicle['currentPlate'];
    if (!mounted || exitJournal.openFor(plate, vehicle['entryTime']) != null) return;
    final type = vehicle['currentType'] ?? 'SMALL';
    final entry = DateTime.tryParse('${vehicle['entryTime']}')?.toLocal();
    final debt = entry == null ? null : _estimate(type, entry);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Kaçak işaretle'),
        content: Text('${formatPlate(plate)} kaçak olarak işaretlensin mi? Tahmini borç: ${debt == null ? '—' : formatMoney(debt)}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Vazgeç')),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: ctx.bp.danger, foregroundColor: ctx.bp.onDanger, minimumSize: const Size(BpSize.tap, BpSize.tap)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Kaçak işaretle'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _schedule(vehicle, ExitKind.runaway, null, debt ?? 0);
  }

  /// İşlem günlüğe yazılır ve 5 sn BEKLETİLİR; ancak süre dolunca sunucuya gider. "Geri al" ile hiçbir şey gönderilmez.
  Future<void> _schedule(dynamic vehicle, ExitKind kind, String? method, double amount) async {
    final intent = ExitIntent(
      kind: kind,
      plate: vehicle['currentPlate'],
      foreign: vehicle['foreignPlate'] == true,
      countryCode: parseCountryCode(vehicle['foreignCountryCode']),
      method: method,
      amount: amount,
      spotId: (vehicle['id'] as num?)?.toInt(),
      entryTime: vehicle['entryTime']?.toString(),
      username: AppConstants.currentUser,
    );
    final stored = await exitJournal.begin(intent);
    if (stored == null) {
      _showSnack('${formatPlate(intent.plate)} için bir işlem sürüyor. Sonucunu bekleyin.');
    } else if (!stored) {
      _showSnack('${formatPlate(intent.plate)} işlemi telefona yazılamadı. Sonucu görene kadar uygulamayı açık tutun.',
          duration: const Duration(seconds: 7));
    }
    if (mounted) _ensurePendingTick();
  }

  void _ensurePendingTick() {
    _pendingTick ??= Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted || exitJournal.waiting.isEmpty) {
        t.cancel();
        _pendingTick = null;
      }
      if (mounted) setState(() {});
    });
  }

  Future<void> _undo(ExitIntent i) async {
    // İstek yola çıktıysa artık geri alınamaz
    if (await exitJournal.undo(i.id)) _showSnack('${formatPlate(i.plate)}: ${i.kind.label} iptal edildi.');
  }

  /// Ödeme/kaçak sonucu. Kesinleşmeyen işlem günlükte kalır ve üstteki bantta görünür.
  void _onExitEvent(ExitEvent e) {
    if (!mounted) return;
    final i = e.intent;
    final plate = formatPlate(i.plate);
    final body = e.body;
    switch (e.kind) {
      case ExitEventKind.saved when i.kind == ExitKind.checkOut:
        final fee = (body is Map && body['fee'] is num) ? body['fee'] as num : i.amount;
        final method = (body is Map ? body['paymentMethod'] as String? : null) ?? i.method;
        _showSnack('$plate çıkış yapıldı — ${formatMoney(fee)} (${methodLabel(method)})', tone: BadgeTone.success);
      case ExitEventKind.saved:
        final debt = (body is Map && body['debt'] is num) ? body['debt'] as num : i.amount;
        _showSnack('$plate kaçak olarak işaretlendi — borç ${formatMoney(debt)}', tone: BadgeTone.danger);
      case ExitEventKind.confirmed:
        _showSnack('$plate: ${i.kind == ExitKind.checkOut ? 'ödeme' : 'kaçak kaydı'} sisteme geçmiş, işlem tamam.',
            tone: BadgeTone.success);
      case ExitEventKind.problem:
        final pay = i.kind == ExitKind.checkOut;
        final text = switch (i.state) {
          ExitState.unknown when pay => 'Ödemenin sonucu doğrulanamadı, kontrol ediliyor. Yeniden ödeme almayın.',
          ExitState.unknown => 'Kaçak kaydının sonucu doğrulanamadı, kontrol ediliyor.',
          ExitState.notSaved => '${pay ? 'Ödeme' : 'Kaçak kaydı'} henüz sisteme geçmedi. Üstteki sarı banda dokunun.',
          _ => 'Araç başka bir işlemle çıkmış. Üstteki sarı banda dokunun.',
        };
        _showSnack('$plate: $text', duration: const Duration(seconds: 7));
    }
    // Sonuç belirsizse okuma da büyük olasılıkla başarısız olur; diğer durumlarda liste eskimiştir
    if (i.state != ExitState.unknown || e.kind != ExitEventKind.problem) scheduleRefresh();
  }

  // --- ARAÇ GİRİŞİ (alt sayfa) ---
  Future<void> showEntryForm(String detectedPlate, {bool foreign = false, String? countryCode}) async {
    if (LicenseStore.readOnly.value) {
      _showSnack(readOnlyReason, tone: BadgeTone.danger);
      return;
    }
    final result = await showEntrySheet(context, detectedPlate, foreign: foreign, countryCode: countryCode);
    if (result == null || !mounted) return;
    await checkInVehicle(result.plate, result.type, result.side,
        foreign: result.foreign, countryCode: result.countryCode);
  }

  void showSpotDetails(dynamic vehicle) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => VehicleDetailScreen(
        vehicle: vehicle,
        onPay: (method, amount) => _payFromDetail(vehicle, method, amount),
        onRunaway: () => _requestRunaway(vehicle),
        onCancelled: scheduleRefresh,
      ),
    ));
  }

  Future<void> scanPlate() async {
    if (LicenseStore.readOnly.value) {
      _showSnack(readOnlyReason, tone: BadgeTone.danger);
      return;
    }
    // Canlı kamera: aynı plaka 2 karede okununca kendiliğinden döner ('' = elle yaz, null = vazgeç)
    final scan = await Navigator.push<PlateScan>(context, MaterialPageRoute(builder: (_) => const PlateScannerScreen()));
    if (scan == null || !mounted) return;
    await showEntryForm(scan.plate, foreign: scan.foreign, countryCode: scan.countryCode);
  }

  // --- GÖRÜNÜM ---
  // Çevrimdışı kuyrukta bekleyen giriş: sunucuya henüz gitmedi, ödeme alınamaz
  Widget _buildQueuedCard(PendingEntry e) {
    final c = context.bp;
    final inside = DateTime.now().difference(e.createdAt);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 6),
      child: Material(
        color: c.warningSoft,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(BpSize.rMd), side: BorderSide(color: c.warning, width: 2)),
        child: InkWell(
          customBorder: RoundedRectangleBorder(borderRadius: BorderRadius.circular(BpSize.rMd)),
          onTap: Attention.open,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 104),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: PlateBadge(e.plate, foreign: e.foreign, countryCode: e.foreignCountryCode))),
                      const SizedBox(width: 4),
                      Icon(iconForCode(e.type), size: 20, color: c.text2),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(formatDurationText(inside), style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.text2)),
                  const SizedBox(height: 6),
                  // Dar kartta taşmasın diye küçülür
                  const FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: StatusBadge('Beklemede', tone: BadgeTone.warning, icon: Icons.cloud_upload_outlined)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCarCard(dynamic vehicle) {
    if (vehicle == null) return const SizedBox.shrink();
    if (vehicle is PendingEntry) return _buildQueuedCard(vehicle);
    final c = context.bp;
    final plate = '${vehicle['currentPlate'] ?? '-'}';
    final entry = DateTime.tryParse('${vehicle['entryTime']}')?.toLocal(); // bozuk satır kartı düşürmesin
    final inside = entry == null ? null : DateTime.now().difference(entry);
    final isLong = inside != null && inside >= _longStay;
    final open = exitJournal.openFor(plate, vehicle['entryTime']);
    final isPending = open != null;
    final isSub = vehicle['hasSubscription'] == true;
    final debt = vehicle['accumulatedDebt'];
    final est = isSub ? 0.0 : entry == null ? null : _estimate((vehicle['currentType'] ?? 'SMALL').toString(), entry);
    final feeText = isSub ? 'Abone' : (est == null ? '—' : formatMoney(est));

    // Öncelik: bekleyen işlem > abone > uzun kalış
    final Color border = isPending ? c.warning : (isSub ? c.sub : (isLong ? c.warning : c.border));
    final Color bg = isPending ? c.warningSoft : (isSub ? c.subSoft : c.surface);
    final Color durColor = isLong ? c.warning : c.text2;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 6),
      child: Semantics(
        button: true,
        child: Material(
          color: bg,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(BpSize.rMd), side: BorderSide(color: border, width: 2)),
          child: InkWell(
            customBorder: RoundedRectangleBorder(borderRadius: BorderRadius.circular(BpSize.rMd)),
            onTap: open == null
                ? () => showSpotDetails(vehicle)
                : (open.state == ExitState.unknown ? Attention.open : null),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 104),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                            child: FittedBox(
                                fit: BoxFit.scaleDown, child: PlateBadge(plate,
                                    foreign: vehicle['foreignPlate'] == true,
                                    countryCode: parseCountryCode(vehicle['foreignCountryCode'])))),
                        const SizedBox(width: 4),
                        Icon(iconForCode(vehicle['currentType']), size: 20, color: c.text2),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Flexible(
                          child: Text(inside == null ? '—' : formatDurationText(inside),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: durColor)),
                        ),
                        const SizedBox(width: 4),
                        Text(feeText,
                            style: TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w800, color: isSub && !isPending ? c.onSubSoft : null)),
                      ],
                    ),
                    if (isPending || (debt is num && debt > 0) || isSub) ...[
                      const SizedBox(height: 6),
                      Wrap(spacing: 4, runSpacing: 4, children: [
                        if (open != null)
                          StatusBadge(open.state == ExitState.unknown ? 'Kontrol ediliyor' : 'Ödeme sürüyor',
                              tone: BadgeTone.warning),
                        if (debt is num && debt > 0) StatusBadge('Eski borç ${formatMoney(debt)}', tone: BadgeTone.danger),
                        if (isSub) const StatusBadge('Abone', tone: BadgeTone.sub),
                      ]),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // Gönderilmeyi bekleyen işlemler (5 sn içinde geri alınabilir): koyu bilgi çubuğu
  Widget _buildPendingBars() {
    final c = context.bp;
    final waiting = exitJournal.waiting.toList();
    if (waiting.isEmpty) return const SizedBox.shrink();
    return Column(
      children: waiting.map((p) {
        return Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
          decoration: BoxDecoration(color: c.text, borderRadius: BorderRadius.circular(BpSize.rMd)),
          child: Row(
            children: [
              Expanded(
                child: Text('${formatPlate(p.plate)} · ${p.summary} · ${exitJournal.secondsLeft(p.id)} sn', style: TextStyle(color: c.bg, fontSize: 15)),
              ),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: c.bg),
                onPressed: () => _undo(p),
                child: const Text('Geri al', style: TextStyle(decoration: TextDecoration.underline, fontWeight: FontWeight.w800)),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  Widget _buildRoadDivider() {
    final c = context.bp;
    return Container(
      width: 36,
      color: c.asphalt,
      child: Center(
        child: Container(width: 3, margin: const EdgeInsets.symmetric(vertical: 14), color: c.asphaltLine.withValues(alpha: 0.8)),
      ),
    );
  }

  List<dynamic> _applyFilters(List<dynamic> list) {
    final q = _search.text.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');
    var out = list.where((v) {
      if (_hideSubscribers && v['hasSubscription'] == true) return false;
      if (q.isNotEmpty && !v['currentPlate'].toString().toUpperCase().contains(q)) return false;
      return true;
    }).toList();
    if (_sortLongest) {
      // Giriş zamanı eski olan (en uzun kalan) önce; ISO metinler zaman sırasına uyar
      out.sort((a, b) => a['entryTime'].toString().compareTo(b['entryTime'].toString()));
    }
    return out;
  }

  Widget _filterChip(String label, IconData icon, bool selected, ValueChanged<bool> onSelected) {
    return FilterChip(
      label: Text(label),
      avatar: Icon(icon, size: 18),
      selected: selected,
      showCheckmark: false,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      visualDensity: VisualDensity.standard,
      onSelected: onSelected,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = context.bp;

    // Araçları "Yön"lerine göre iki farklı listeye ayırıyoruz
    final all = activeVehicles;
    // Kuyrukta bekleyen girişler kendi kaldırımının başında görünür
    final q = _search.text.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');
    final queued = entryQueue.items.value
        .where((e) => e.street == _backendStreetEnum && e.zoneId == widget.zoneId && (q.isEmpty || e.plate.contains(q)))
        .toList();
    final leftVehicles = [
      ...queued.where((e) => e.side != 'RIGHT'),
      ..._applyFilters(all.where((v) => v['side'] == 'LEFT' || v['side'] == null).toList()),
    ];
    final rightVehicles = [
      ...queued.where((e) => e.side == 'RIGHT'),
      ..._applyFilters(all.where((v) => v['side'] == 'RIGHT').toList()),
    ];

    // Hangi taraf daha uzunsa, otoparkın uzunluğu o kadar olacak! (Sınırsız Büyüme)
    final int rowCount = max(leftVehicles.length, rightVehicles.length);
    final title = zoneTitle(widget.streetName, widget.zoneName);
    final subCount = all.where((v) => v['hasSubscription'] == true).length;
    final upFrom = TariffStore.current.value?.upcoming?.effectiveFrom;

    return ColoredBox(
      color: c.bg,
      child: Stack(
        children: [
          Column(
            children: [
              BpHeader(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    LiveConnectionBanner(
                        pending: exitJournal.items.value
                            .where((i) => i.state == ExitState.waiting || i.state == ExitState.sending)
                            .length),
                    const SizedBox(height: 10),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: Text(title,
                              maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                        ),
                        const SizedBox(width: 8),
                        Text('${all.length} araç${subCount > 0 ? ' · $subCount abone' : ''}',
                            style: TextStyle(fontSize: 14, color: c.text2)),
                      ],
                    ),
                    if (upFrom != null) ...[
                      const SizedBox(height: 6),
                      Row(children: [
                        Icon(Icons.info_outline, size: 16, color: c.text2),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text("${formatDayMonth(upFrom)} ${formatHm(upFrom)}'den itibaren yeni tarife",
                              style: TextStyle(fontSize: 13, color: c.text2)),
                        ),
                      ]),
                    ],
                    const SizedBox(height: 10),
                    BpSearchField(controller: _search, hint: 'Plaka ara', onChanged: (_) => setState(() {})),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 0,
                      children: [
                        _filterChip('En uzun önce', Icons.schedule, _sortLongest, (v) => setState(() => _sortLongest = v)),
                        _filterChip('Aboneleri gizle', Icons.card_membership, _hideSubscribers, (v) => setState(() => _hideSubscribers = v)),
                      ],
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                child: Row(
                  children: [
                    Expanded(
                        child: Text('SOL KALDIRIM · ${leftVehicles.length}',
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text2))),
                    const SizedBox(width: 36),
                    Expanded(
                        child: Text('SAĞ KALDIRIM · ${rightVehicles.length}',
                            textAlign: TextAlign.end, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text2))),
                  ],
                ),
              ),
              Expanded(
                child: rowCount == 0
                    ? _buildEmpty(c, all.isEmpty)
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(6, 0, 6, 180),
                        itemCount: rowCount,
                        itemBuilder: (context, index) {
                          // Her satırda soldan ve sağdan sıradaki aracı alıyoruz
                          final leftVehicle = index < leftVehicles.length ? leftVehicles[index] : null;
                          final rightVehicle = index < rightVehicles.length ? rightVehicles[index] : null;

                          return IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(child: _buildCarCard(leftVehicle)), // Sol Kaldırım (Geldikçe dolar)
                                _buildRoadDivider(), // Asfalt
                                Expanded(child: _buildCarCard(rightVehicle)), // Sağ Kaldırım (Geldikçe dolar)
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
          Positioned(
            left: 12,
            right: 12,
            bottom: 12,
            child: Column(
              key: _actionsKey,
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ReadOnlyGate(
                      builder: (_, ro) => Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Tooltip(
                            message: ro ? readOnlyReason : 'Elle araç ekle',
                            child: SizedBox(
                              width: BpSize.tapLg,
                              height: BpSize.tapLg,
                              child: OutlinedButton(
                                style: OutlinedButton.styleFrom(
                                  padding: EdgeInsets.zero,
                                  foregroundColor: c.primary,
                                  side: BorderSide(color: ro ? c.border : c.primary, width: 2),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(BpSize.rLg)),
                                ),
                                onPressed: ro ? null : () => showEntryForm(''),
                                child: const Icon(Icons.add, size: 26),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Tooltip(
                            message: ro ? readOnlyReason : 'Plaka tara',
                            child: FloatingActionButton.extended(
                              heroTag: null,
                              // FAB onPressed null olunca soluklaşmaz; pasif görünümü elle verilir
                              backgroundColor: ro ? c.surface2 : null,
                              foregroundColor: ro ? c.text2 : null,
                              elevation: ro ? 0 : null,
                              onPressed: ro ? null : scanPlate,
                              icon: const Icon(Icons.photo_camera_outlined),
                              label: const Text('Plaka tara'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                _buildPendingBars(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(BilParkColors c, bool streetEmpty) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(streetEmpty ? Icons.local_parking : Icons.search_off, size: 56, color: c.borderStrong),
            const SizedBox(height: 12),
            Text(
              streetEmpty ? 'Sokak boş. Araç eklemek için “Plaka tara” veya + düğmesini kullanın.' : 'Aramanıza uyan araç yok.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 16, color: c.text2),
            ),
          ],
        ),
      ),
    );
  }
}

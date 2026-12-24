import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'core/api_client.dart';
import 'core/constants.dart';
import 'core/entry_queue.dart';
import 'core/error_log.dart';
import 'core/exit_journal.dart';
import 'core/format.dart';
import 'core/license.dart';
import 'core/live_sync.dart';
import 'core/refresh_coalescer.dart';
import 'core/session.dart';
import 'core/session_store.dart';
import 'core/street_feed.dart';
import 'core/tariff.dart';
import 'core/unsent_entries.dart';
import 'core/user_update.dart';
import 'core/vehicle_types.dart';
import 'core/theme.dart';
import 'screens/auth_screen.dart';
import 'screens/dashboard_screen.dart';
import 'screens/history_screen.dart';
import 'screens/parking_map_screen.dart';
import 'widgets/attention_bar.dart';
import 'widgets/bp_snack.dart';
import 'widgets/license_banner.dart';
import 'widgets/session_owner_bar.dart';

const String _themeModeKey = 'themeMode';
const String _legacyDarkKey = 'isDarkMode';

/// Tüm uygulamanın tema tercihini (Açık / Koyu / Sistem) dinleyen global haberci.
final ValueNotifier<ThemeMode> themeNotifier = ValueNotifier(ThemeMode.system);

ThemeMode _parseThemeMode(String? s) {
  switch (s) {
    case 'light':
      return ThemeMode.light;
    case 'dark':
      return ThemeMode.dark;
    default:
      return ThemeMode.system;
  }
}

/// Kayıtlı tercihi okur; eski `isDarkMode` (bool) anahtarı varsa yeni biçime taşır.
Future<ThemeMode> loadThemeMode(SharedPreferences prefs) async {
  final saved = prefs.getString(_themeModeKey);
  if (saved != null) return _parseThemeMode(saved);
  final legacy = prefs.getBool(_legacyDarkKey);
  if (legacy != null) {
    final mode = legacy ? ThemeMode.dark : ThemeMode.light;
    await prefs.setString(_themeModeKey, mode.name);
    await prefs.remove(_legacyDarkKey);
    return mode;
  }
  return ThemeMode.system;
}

Future<void> setThemeMode(ThemeMode mode) async {
  themeNotifier.value = mode;
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(_themeModeKey, mode.name);
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  errorLog.install();
  final prefs = await SharedPreferences.getInstance();
  themeNotifier.value = await loadThemeMode(prefs);
  runApp(BilParkApp(session: await restoreSession(prefs)));
}

/// Aynı gün içinde yeniden açılışta oturumu kaldığı yerden sürdürür (ağ gerekmez); olmazsa null ve giriş ekranı.
/// Kullanıcı, kuyruk ve günlük yüklenmeden ÖNCE bilinir: bekleyen kayıtlar sahibine göre süzülür.
Future<SessionRecord?> restoreSession(SharedPreferences prefs, {DateTime? now}) async {
  final token = await ApiClient.getToken();
  final rec = await SessionStore.restore(prefs, token: token, now: now);
  if (rec == null) {
    if (token != null) await ApiClient.clearToken();
    return null;
  }
  AppConstants.currentUser = rec.user;
  AppConstants.currentRole = rec.role;
  final assigned = rec.assignedZoneId;
  AppConstants.assignedZone = assigned == null ? null : {'id': assigned};
  final catalog = await SessionStore.loadCatalog();
  final tariff = catalog?.tariff;
  VehicleTypeStore.applyList(catalog?.vehicleTypes);
  if (tariff is Map) TariffStore.applyPayload(Map<String, dynamic>.from(tariff));
  return rec;
}

class BilParkApp extends StatelessWidget {
  /// Kaldığı yerden sürdürülen oturum; null: giriş ekranı.
  final SessionRecord? session;

  const BilParkApp({super.key, this.session});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: themeNotifier,
      builder: (context, mode, child) {
        return MaterialApp(
          navigatorKey: navigatorKey,
          debugShowCheckedModeBanner: false,
          title: AppConstants.appName,
          theme: BilParkTheme.light(),
          darkTheme: BilParkTheme.dark(),
          themeMode: mode,
          builder: (context, child) {
            final dark = Theme.of(context).brightness == Brightness.dark;
            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
              child: AttentionHost(child: child ?? const SizedBox.shrink()),
            );
          },
          routes: {'/': (_) => const AuthScreen()}, // çıkışta her zaman buraya dönülür
          onGenerateInitialRoutes: (_) => [
            MaterialPageRoute<void>(
                builder: (_) => session == null ? const AuthScreen() : MainContainer.restored(session!)),
          ],
        );
      },
    );
  }
}

class MainContainer extends StatefulWidget {
  final String streetCode; // sunucudaki cadde kodu
  final String streetName; // görünen cadde adı
  final int? zoneId;
  final String? zoneName;

  /// Uygulama yeniden açıldı ve oturum şifre sorulmadan sürdü.
  final bool restored;

  const MainContainer({super.key, required this.streetCode, required this.streetName, this.zoneId, this.zoneName})
      : restored = false;

  MainContainer.restored(SessionRecord s, {super.key})
      : streetCode = s.streetCode,
        streetName = s.streetName,
        zoneId = s.zoneId,
        zoneName = s.zoneName,
        restored = true;

  @override
  State<MainContainer> createState() => _MainContainerState();
}

/// Sunucudan okunan, araç listesi dışındaki ekran verileri. Listenin tek sahibi [StreetFeed]'dir.
enum _Data { summary, history, runaways }

class _MainContainerState extends State<MainContainer> with WidgetsBindingObserver {
  static const int _home = 0, _street = 1, _history = 2, _runaways = 3;

  static int _live = 0; // ağaçtaki kabuk sayısı (yeniden girişte eskisi yenisinden sonra kapanabilir)

  int _index = _home;
  // Cadde ekranı baştan kurulur ve hiç atılmaz; Geçmiş ve Kaçaklar ilk açılışta kurulur.
  final Set<int> _visited = {_home, _street};
  final _dashKey = GlobalKey<DashboardScreenState>();
  final _mapKey = GlobalKey<ParkingMapScreenState>();
  final _historyKey = GlobalKey<HistoryScreenState>();
  final _runawayKey = GlobalKey<HistoryScreenState>();

  /// İçerideki araçların tek sahibi; Ana sayfa ve Cadde yalnızca bunu dinler.
  late final StreetFeed _feed = StreetFeed(
      street: widget.streetCode,
      zoneId: widget.zoneId,
      cursor: liveSync.cursor,
      lastSync: () => liveSync.lastSync.value);

  final List<StreamSubscription<Object?>> _subs = [];

  // Özet, geçmiş ve kaçaklar olayla eskir; okuma birleştirilir (en çok 2,5 sn'de bir), yalnızca GÖRÜNEN sekme için ve
  // uygulama öndeyken yapılır.
  late final RefreshCoalescer _gate =
      RefreshCoalescer(action: _backgroundRefresh, canRun: () => _foreground);
  bool _foreground = true;
  final Set<_Data> _dirty = {}; // eskidiği bilinen ama henüz çekilmemiş veriler
  final Map<_Data, DateTime> _fetchedAt = {};

  /// Olay gelmese de bu süreden eski özet/geçmiş, sekmeye dönüşte tazelenir (ör. aynı görevlinin başka telefonu).
  static const Duration _maxAge = Duration(minutes: 10);

  /// Arka planda bu kadar kalınca canlı bağlantı ve zamanlayıcılar durur. Fotoğraf, telefon görüşmesi, mesaj gibi kısa
  /// çıkışlar bağlantıyı koparmasın; 60 sn aynı zamanda sessiz bağlantının ölü sayıldığı süredir, daha uzunu arka
  /// planda telefonu 25 sn'de bir uyandırmaktan başka işe yaramaz.
  static const Duration _backgroundLimit = Duration(seconds: 60);
  Timer? _suspendTimer;
  DateTime? _awaySince;
  Timer? _minute; // gün dönümü denetimi (yalnızca öndeyken)

  // Sürdürülen oturum
  late bool _askOwner = widget.restored && AppConstants.currentUser != null;
  late bool _unconfirmed = widget.restored; // /me ile henüz teyit edilmedi
  bool _confirming = false;
  bool _leaving = false;

  // Bağlantı gelince çevrimdışı giriş kuyruğu boşaltılır; bir kesintiden sonra bütün telefonlar aynı anda
  // göndermesin diye başlangıç 0-20 sn rastgele geciktirilir.
  void _onLiveStatus() {
    if (liveSync.status.value != LiveStatus.online) return;
    entryQueue.flushLater();
    unawaited(exitJournal.checkOpen()); // sonucu belirsiz ödeme/kaçak sunucudan sorulur (yalnızca okuma)
    unawaited(_confirmSession());
    _feed.onOnline();
    if (TariffStore.current.value == null) TariffStore.load(); // açılışta alınamamış olabilir
    // Bağlantı yokken çekilemeyen veriler
    if (_dirty.intersection(_dataOf(_index)).isNotEmpty) _gate.request();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _live++;
    LicenseStore.attach();
    TariffStore.current.addListener(_saveCatalog);
    VehicleTypeStore.active.addListener(_saveCatalog);
    _subs.addAll([
      liveSync.events.listen(_onEvent),
      liveSync.reloads.listen(_onReload),
      entryQueue.results.listen(_onQueueResult),
      exitJournal.events.listen(_onExitEvent),
    ]);
    liveSync.onDeactivated = _onDeactivated;
    entryQueue.load().then((_) => entryQueue.flushLater(maxJitter: const Duration(seconds: 5)));
    exitJournal.load().then((_) => exitJournal.checkOpen());
    unsentEntries.load();
    liveSync.status.addListener(_onLiveStatus);
    if (widget.restored) unawaited(_feed.restore());
    unawaited(_confirmSession());
    _feed.setVisible(true);
    _startMinute();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Attention.active.value = true;
      liveSync.start(zoneId: widget.zoneId);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _suspendTimer?.cancel();
    _minute?.cancel();
    _pages.dispose();
    _gate.dispose();
    for (final s in _subs) {
      s.cancel();
    }
    _feed.dispose();
    TariffStore.current.removeListener(_saveCatalog);
    VehicleTypeStore.active.removeListener(_saveCatalog);
    liveSync.status.removeListener(_onLiveStatus);
    _live--;
    if (_live == 0) {
      liveSync.onDeactivated = null;
      ApiClient.onReadOnly = null;
      LicenseStore.reset();
      liveSync.stop();
    }
    // Oturum hangi yolla kapanırsa kapansın otomatik gönderim durur; kayıtlar diskte bekler. Kare bitince yapılır:
    // bu değişiklikler üstteki bandı yeniden çizdirir, ağaç sökülürken çizim istenemez.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_live > 0) return;
      Attention.active.value = false;
      entryQueue.stop();
      exitJournal.stop();
    });
    super.dispose();
  }

  // --- Ön plan / arka plan ---

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _updateFeedVisibility();
    if (_foreground) return _onForeground();
    _minute?.cancel();
    _minute = null;
    if (state == AppLifecycleState.inactive) return; // bildirim perdesi, izin penceresi: hâlâ ekranda
    _awaySince ??= DateTime.now();
    _suspendTimer ??= Timer(_backgroundLimit, liveSync.pause);
    unawaited(_feed.saveNow()); // Android süreci bundan sonra her an öldürebilir
  }

  void _onForeground() {
    final away = _awaySince;
    _awaySince = null;
    _suspendTimer?.cancel();
    _suspendTimer = null;
    if (!SessionStore.isToday(DateTime.now())) {
      unawaited(_signOut(_newDayMessage, settle: const Duration(seconds: 4)));
      return;
    }
    _startMinute();
    ApiClient.renewConnections(); // arka planda bekleyen bağlantılar ölmüş olabilir
    // Android arka plandaki süreci dondurunca zamanlayıcı da çalışmaz: geçen süreye bakılır
    if (away != null && DateTime.now().difference(away) >= _backgroundLimit) liveSync.pause();
    liveSync.resume(); // duraklatıldıysa kaldığı sürümden sürer; liste yeniden yüklenmez
    unawaited(exitJournal.checkOpen());
    entryQueue.flushLater(maxJitter: const Duration(seconds: 5));
    _gate.resume();
    _flushTab(_index, includeAged: true);
  }

  static const String _newDayMessage = 'Yeni gün başladı. Devam etmek için yeniden giriş yapın.';

  void _startMinute() => _minute ??= Timer.periodic(const Duration(minutes: 1), (_) {
        // Görevli o an bir form ya da araç detayındaysa yarım bırakılmaz; bağlantı yoksa yeniden giremeyeceği için
        // beklenir. İkisi de geçince (ya da uygulama kapanıp açılınca) oturum biter.
        if (SessionStore.isToday(DateTime.now()) || !mounted) return;
        if (liveSync.status.value != LiveStatus.online || ModalRoute.of(context)?.isCurrent != true) return;
        if (exitJournal.waiting.isNotEmpty) return;
        unawaited(_signOut(_newDayMessage));
      });

  void _updateFeedVisibility() => _feed.setVisible(_foreground && (_index == _home || _index == _street));

  // --- Araç listesi dışındaki veriler ---

  /// Bir sekmenin gösterdiği veriler (araç listesi hariç).
  Set<_Data> _dataOf(int tab) => switch (tab) {
        _home => {_Data.summary},
        _street => const {},
        _history => {_Data.history},
        _ => {_Data.runaways},
      };

  /// [tab] sekmesinin kirli (ve [includeAged] ise eskimiş ya da bağlantı kopukken ziyaret edilen) verilerini çeker.
  /// [includeAged] kullanıcının ekrana dönüşüdür; değilse arka plan okumasıdır (sunucu yoğunken yinelenmez).
  /// Çekilemeyen veri kirli kalır; hata döner.
  Future<ApiException?> _flushTab(int tab, {required bool includeAged}) async {
    if (!mounted) return null;
    final now = DateTime.now();
    final aged = includeAged && liveSync.status.value != LiveStatus.online;
    final todo = <_Data>{};
    for (final t in _dataOf(tab)) {
      final last = _fetchedAt[t];
      if (_dirty.contains(t) || aged || (includeAged && last != null && now.difference(last) > _maxAge)) todo.add(t);
    }
    if (todo.isEmpty) return null;
    _dirty.removeAll(todo);
    for (final t in todo) {
      _fetchedAt[t] = now;
    }
    final background = !includeAged;
    final error = await switch (tab) {
      _home => _dashKey.currentState?.refreshSummary(background: background),
      _history => _historyKey.currentState?.refresh(background: background),
      _ => _runawayKey.currentState?.refresh(background: background),
    };
    if (error != null) _dirty.addAll(todo);
    return error;
  }

  Future<void> _backgroundRefresh() async =>
      RefreshDeferred.throwIfBusy(await _flushTab(_index, includeAged: false));

  void _stale(Set<_Data> data) {
    _dirty.addAll(data);
    _gate.request();
  }

  // --- Canlı senkron ---

  /// Oturumun başlangıç sürümü alındı ya da arada kaçan olaylar oynatılamıyor: bütün ekran verisi baştan alınır.
  /// Yüklemeler sürüm alındıktan SONRA başlar; önce başlasaydı aradaki değişikliğin olayı hiç gelmezdi.
  void _onReload(SyncReload why) {
    TariffStore.load();
    VehicleTypeStore.load();
    LicenseStore.load();
    _feed.resync();
    _dirty.addAll({
      _Data.summary,
      if (_visited.contains(_history)) _Data.history,
      if (_visited.contains(_runaways)) _Data.runaways,
    });
    if (_foreground) {
      unawaited(_flushTab(_index, includeAged: false).then((e) {
        if (e != null) _gate.request();
      }));
    }
  }

  void _onEvent(SyncEvent e) {
    if (!mounted) return;
    switch (e.type) {
      case 'TARIFF_UPDATED':
        final before = TariffStore.current.value;
        TariffStore.applyPayload(e.payload);
        // Etkin tip kümesi tarife akışıyla değişir; olay ayrıca gelse de liste sunucudan tazelenir
        VehicleTypeStore.load();
        final now = TariffStore.current.value;
        final up = now?.upcoming;
        final from = up?.effectiveFrom;
        final String msg;
        if (up != null && before?.upcoming?.id != up.id && from != null) {
          msg = 'Yeni tarife zamanlandı: ${formatDayMonth(from)} ${formatHm(from)}';
        } else if (before != null && now != null && before.id != now.id) {
          msg = 'Yeni tarife yürürlüğe girdi';
        } else {
          msg = 'Tarife güncellendi';
        }
        // Kuyrukta bekleyen eski tarife bildirimi yenisinin önüne geçmesin
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(bpSnackBar(context, msg));
      case 'VEHICLE_TYPES_UPDATED':
        VehicleTypeStore.applyPayload(e.payload);
        VehicleTypeStore.load();
      case 'LICENSE_UPDATED':
        LicenseStore.load();
      case 'USER_UPDATED':
        final who = e.payload['username'];
        if (who == AppConstants.currentUser) _onUserUpdated(e.payload);
      case 'VEHICLE_ENTERED' || 'VEHICLE_EXITED' || 'VEHICLE_RUNAWAY' || 'VEHICLE_CANCELLED' || 'RECORD_CANCELLED':
        exitJournal.onVehicleEvent(e.payload['plate']);
        if (!_feed.isMine(e)) return;
        _feed.onEvent(e);
        // Başkasının çıkışı bu görevlinin özetini değiştirmez; kendi çıkışı [_onExitEvent] ile gelir
        switch (e.type) {
          case 'VEHICLE_EXITED':
            _stale({_Data.history});
          case 'VEHICLE_RUNAWAY':
            _stale({_Data.runaways});
          case 'RECORD_CANCELLED':
            _stale({_Data.summary, _Data.history, _Data.runaways});
        }
    }
  }

  // --- Kendi işlemlerimizin sonucu ---

  void _onQueueResult(EntrySendResult r) {
    if (r.kind == EntryResultKind.sent) {
      _feed.checkedIn(r.body, sentAt: r.sentAt);
    } else if (r.entry.street == widget.streetCode && r.entry.zoneId == widget.zoneId) {
      _feed.requestList(); // sunucu reddetti: eldeki liste gerçeği göstermiyor olabilir
    }
  }

  void _onExitEvent(ExitEvent e) {
    switch (e.kind) {
      case ExitEventKind.saved || ExitEventKind.confirmed:
        _feed.left(e.intent.spotId);
        _stale({_Data.summary, e.intent.kind == ExitKind.checkOut ? _Data.history : _Data.runaways});
      case ExitEventKind.problem when e.intent.state == ExitState.closedElsewhere:
        _feed.left(e.intent.spotId);
      case ExitEventKind.problem when e.intent.state == ExitState.notSaved:
        _feed.requestList();
      case ExitEventKind.problem:
        break; // sonuç belirsiz: doğrusunu akış ya da işlem günlüğünün sorgusu getirir
    }
  }

  void _saveCatalog() => unawaited(SessionStore.saveCatalog(
      tariff: TariffStore.lastPayload, vehicleTypes: [for (final t in VehicleTypeStore.active.value) t.toJson()]));

  // --- Oturum ---

  /// Sürdürülen oturumu sunucudan teyit eder. Yanıt alınamazsa çalışma sürer, bağlantı gelince yeniden sorulur;
  /// gerçek 401'i ApiClient ele alır.
  Future<void> _confirmSession() async {
    if (!_unconfirmed || _confirming) return;
    _confirming = true;
    try {
      final me = await ApiClient.get('/me', background: true);
      if (!mounted || me is! Map) return;
      _unconfirmed = false;
      if (_handlingUserUpdate) return; // aynı değişikliğin olayı da geldi, o ele alıyor
      final role = me['role'] as String?;
      final zoneId = (me['zoneId'] as num?)?.toInt();
      if (role != AppConstants.currentRole || zoneId != (AppConstants.assignedZone?['id'] as num?)?.toInt()) {
        await _applyUserChange(role, zoneId, me['zoneName'] as String?);
      }
    } on ApiException {
      // çevrimdışı ya da sunucu yoğun
    } finally {
      _confirming = false;
    }
  }

  /// "Ben değilim": telefon başkasında. Önceki görevlinin vardiyası sunucuda kapatılmaz (o karar onundur); bekleyen
  /// kayıtları bağlantı varsa onun adına gönderilmeye çalışılır, kalanı telefonda onun adıyla bekler.
  Future<void> _notMe() async {
    if (_leaving) return;
    if (liveSync.status.value == LiveStatus.offline && !await _leaveOffline()) return;
    if (!mounted) return;
    setState(() => _leaving = true);
    final send = liveSync.status.value == LiveStatus.online && !PendingWork.current().isEmpty;
    await _signOut(null, settle: send ? const Duration(seconds: 5) : Duration.zero);
  }

  /// Bağlantı yokken çıkan kimse yeniden giremez; yanlış dokunuş görevliyi çalışamaz bırakmasın.
  Future<bool> _leaveOffline() async =>
      await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('Şu an bağlantı yok'),
          content: const Text('Şimdi çıkarsanız bağlantı gelene kadar kimse giriş yapamaz.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('Yine de çık')),
            FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(BpSize.tap, BpSize.tap)),
                onPressed: () => Navigator.pop(d, false),
                child: const Text('Vazgeç')),
          ],
        ),
      ) ??
      false;

  bool _signingOut = false;

  /// Oturumu kapatıp giriş ekranına döner. Onaylanmış işlemler token silinmeden önce gönderilir; gönderilemeyen
  /// telefonda kalır ve yeniden girişte görünür. [logoutFirst]: vardiya sunucuda da kapatılmaya çalışılır.
  Future<void> _signOut(String? message,
      {bool logoutFirst = false, Duration settle = const Duration(seconds: 10)}) async {
    if (_signingOut) return;
    _signingOut = true;
    if (settle > Duration.zero) await settlePendingWork(limit: settle);
    await closeSession(notifyServer: logoutFirst); // sunucuya ulaşılamasa da yerel çıkış yapılır
    final nav = navigatorKey.currentState;
    if (nav == null) return;
    nav.pushAndRemoveUntil(MaterialPageRoute(builder: (_) => AuthScreen(message: message)), (route) => false);
  }

  /// Yönetici hesabı pasife aldı: oturum yerelde kapatılır (sunucuya /auth/logout gitmez).
  Future<void> _onDeactivated() => _signOut(ApiClient.deactivatedMessage);

  bool _handlingUserUpdate = false;

  /// Rol ya da saha değişti: güncel bilgi /me'den alınır. Saha değişince yeniden giriş en güvenli yoldur;
  /// giriş akışı sahayı login yanıtından alır ve vardiyayı yeni sahada açar.
  Future<void> _onUserUpdated(Map<String, dynamic> payload) async {
    if (_handlingUserUpdate) return;
    _handlingUserUpdate = true;
    try {
      var role = payload['role'] as String?;
      var zoneId = (payload['zoneId'] as num?)?.toInt();
      String? zoneName;
      try {
        final me = await ApiClient.get('/me');
        if (me is Map) {
          role = me['role'] as String?;
          zoneId = (me['zoneId'] as num?)?.toInt();
          zoneName = me['zoneName'] as String?;
        }
      } on ApiException catch (ex) {
        if (ex.isUnauthorized) return;
      } catch (_) {
        // /me alınamazsa olay yükü kullanılır
      }
      if (mounted) await _applyUserChange(role, zoneId, zoneName);
    } finally {
      _handlingUserUpdate = false;
    }
  }

  Future<void> _applyUserChange(String? role, int? zoneId, String? zoneName) async {
    switch (decideUserUpdate(role: role, zoneId: zoneId, currentZoneId: widget.zoneId)) {
      case UserUpdateAction.none:
        return;
      case UserUpdateAction.roleChanged:
        await _signOut('Hesabınızın rolü değiştirildi. Saha uygulaması yalnızca memurlar içindir.');
      case UserUpdateAction.zoneChanged:
        await _askRelogin('Sahanız değiştirildi: ${zoneName ?? 'yeni saha'}. '
            'Açık vardiyanız eski sahada kalır; yeni sahada çalışmak için yeniden giriş yapın.');
      case UserUpdateAction.zoneRemoved:
        await _askRelogin('Size atanmış saha kalmadı. Yöneticinize başvurun.');
    }
  }

  Future<void> _askRelogin(String text) async {
    final ctx = navigatorKey.currentContext;
    if (ctx == null) return;
    await showDialog<void>(
      context: ctx,
      barrierDismissible: false,
      builder: (d) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('Saha değişti'),
          content: Text(text),
          actions: [FilledButton(onPressed: () => Navigator.pop(d), child: const Text('Yeniden giriş yap'))],
        ),
      ),
    );
    await _signOut(null, logoutFirst: true);
  }

  final _pages = PageController();
  int? _target; // dokunmayla başlatılan kaydırma sürerken ara sayfalar seçim sayılmaz

  void _select(int i) {
    final firstVisit = _visited.add(i);
    setState(() => _index = i);
    _updateFeedVisibility();
    final cur = _pages.hasClients ? _pages.page?.round() : null;
    if (cur != null && cur != i) {
      _target = i;
      _pages.animateToPage(i, duration: const Duration(milliseconds: 250), curve: Curves.easeOut).whenComplete(() {
        if (_target == i) _target = null;
      });
    }
    if (firstVisit) {
      // ilk kurulumda ekran kendi verisini çeker
      final now = DateTime.now();
      for (final t in _dataOf(i)) {
        _dirty.remove(t);
        _fetchedAt[t] = now;
      }
      return;
    }
    _flushTab(i, includeAged: true); // yalnızca eskimiş/kirli ya da bağlantı kopukken
  }

  /// Şerit görünürken durum çubuğu boşluğunu o üstlenir.
  Widget _withOwnerBar(Widget pages) => Column(
        children: [
          if (_askOwner)
            SessionOwnerBar(
              user: AppConstants.currentUser ?? '',
              leaving: _leaving,
              onNotMe: _notMe,
              onConfirm: () => setState(() => _askOwner = false),
            ),
          Expanded(
              child: Builder(
                  builder: (context) =>
                      MediaQuery.removePadding(context: context, removeTop: _askOwner, child: pages))),
        ],
      );

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _index == _home,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _select(_home);
      },
      child: Scaffold(
        body: LicenseBannerHost(
          // Kaydırarak sekme değişir; tüm sayfalar canlı tutulur (Cadde ekranı hiç atılmaz).
          child: _withOwnerBar(PageView(
            controller: _pages,
            allowImplicitScrolling: true, // komşu sayfa (Cadde) baştan kurulur
            onPageChanged: (i) {
              if (_target == null && i != _index) _select(i);
            },
            children: [
              _KeepAlive(child: DashboardScreen(
                key: _dashKey,
                feed: _feed,
                onNotMe: _askOwner ? null : _notMe, // üstteki şerit açıkken düğme orada
                leaving: _leaving,
                streetCode: widget.streetCode,
                streetName: widget.streetName,
                zoneId: widget.zoneId,
                zoneName: widget.zoneName,
                onOpenStreet: () => _select(_street),
                onScanPlate: () {
                  _select(_street);
                  _mapKey.currentState?.scanPlate();
                },
                onManualEntry: () {
                  _select(_street);
                  _mapKey.currentState?.showEntryForm('');
                },
              )),
              _KeepAlive(
                  child: ParkingMapScreen(
                key: _mapKey,
                feed: _feed,
                streetCode: widget.streetCode,
                streetName: widget.streetName,
                zoneId: widget.zoneId,
                zoneName: widget.zoneName,
              )),
              _KeepAlive(
                  child: _visited.contains(_history)
                      ? HistoryScreen(
                          key: _historyKey,
                          streetCode: widget.streetCode,
                          streetName: widget.streetName,
                          showOnlyRunaways: false)
                      : const SizedBox.shrink()),
              _KeepAlive(
                  child: _visited.contains(_runaways)
                      ? HistoryScreen(
                          key: _runawayKey,
                          streetCode: widget.streetCode,
                          streetName: widget.streetName,
                          showOnlyRunaways: true)
                      : const SizedBox.shrink()),
            ],
          )),
        ),
        bottomNavigationBar: NavigationBar(
          selectedIndex: _index,
          onDestinationSelected: _select,
          destinations: const [
            NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home), label: 'Ana sayfa'),
            NavigationDestination(icon: Icon(Icons.signpost_outlined), selectedIcon: Icon(Icons.signpost), label: 'Cadde'),
            NavigationDestination(icon: Icon(Icons.history), selectedIcon: Icon(Icons.history), label: 'Geçmiş'),
            NavigationDestination(
                icon: Icon(Icons.warning_amber_rounded), selectedIcon: Icon(Icons.warning_rounded), label: 'Kaçaklar'),
          ],
        ),
      ),
    );
  }
}

/// PageView sayfasını ekran dışına çıkınca da canlı tutar (durum, zamanlayıcı ve kuyruk korunur).
class _KeepAlive extends StatefulWidget {
  final Widget child;
  const _KeepAlive({required this.child});

  @override
  State<_KeepAlive> createState() => _KeepAliveState();
}

class _KeepAliveState extends State<_KeepAlive> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

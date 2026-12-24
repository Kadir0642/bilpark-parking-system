import 'package:material_ui/material_ui.dart';
import '../core/constants.dart';
import '../core/entry_queue.dart';
import '../core/exit_journal.dart';
import '../core/format.dart';
import '../core/theme.dart';
import '../core/unsent_entries.dart';
import '../widgets/attention_bar.dart';
import '../widgets/bp_header.dart';
import '../widgets/bp_snack.dart';
import '../widgets/license_banner.dart';
import '../widgets/plate_badge.dart';

/// Bekleyen kayıtlar: sonucu kesinleşmemiş ödeme/kaçak, gönderilemeyen girişler ve kuyruktaki girişler.
/// Her kart tek cümleyle durumu, düğmelerle ne yapılabileceğini söyler.
class AttentionScreen extends StatefulWidget {
  const AttentionScreen({super.key});

  @override
  State<AttentionScreen> createState() => _AttentionScreenState();
}

class _AttentionScreenState extends State<AttentionScreen> {
  final Set<String> _busy = {}; // düğmesine basılmış, işi süren kartlar

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => Attention.screenOpen.value = mounted);
  }

  @override
  void dispose() {
    // Bant bu ekranın üst katmanında: kapanış karesi bittikten sonra yeniden çizilir
    WidgetsBinding.instance.addPostFrameCallback((_) => Attention.screenOpen.value = false);
    super.dispose();
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(bpSnackBar(context, text));
  }

  Future<bool> _ask(String title, String text, String yes) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(text),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Vazgeç')),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(BpSize.tap, BpSize.tap)),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(yes),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _run(String id, Future<void> Function() work) async {
    if (!_busy.add(id)) return;
    setState(() {});
    try {
      await work();
    } finally {
      _busy.remove(id);
      if (mounted) setState(() {});
    }
  }

  static const String _notRemoved = 'Şu an kaldırılamadı, biraz sonra yeniden deneyin.';

  // --- Ödeme / kaçak ---
  Future<void> _checkExit(ExitIntent i) => _run(i.id, () async {
        await exitJournal.check(i.id);
        final now = exitJournal.items.value.where((x) => x.id == i.id).firstOrNull;
        if (now?.state == ExitState.unknown) _snack('Şu an bağlantı yok. Bağlantı gelince kendiliğinden bakılacak.');
        if (now == null) _snack('${formatPlate(i.plate)}: işlem sisteme geçmiş, tamam.');
      });

  Future<void> _retryExit(ExitIntent i) => _run(i.id, () async {
        final r = await exitJournal.retry(i.id,
            confirmAmount: (fee) => _ask(
                'Tutar değişmiş',
                'Siz ${formatMoney(i.amount)} aldınız, sistemdeki tutar şimdi ${formatMoney(fee)}. '
                    '${formatMoney(fee)} olarak kaydedilsin mi?',
                'Kaydet'));
        final now = exitJournal.items.value.where((x) => x.id == i.id).firstOrNull;
        switch (r) {
          case RetryOutcome.sent when now == null:
            _snack('${formatPlate(i.plate)}: işlem kaydedildi.');
          case RetryOutcome.unreachable:
            _snack('Şu an bağlantı yok. Biraz sonra yeniden basın.');
          default:
        }
      });

  Future<void> _dismissExit(ExitIntent i) => _run(i.id, () async {
        if (i.state != ExitState.closedElsewhere) {
          final ok = await _ask(
              'Listeden kaldırılsın mı?',
              i.state == ExitState.unknown
                  ? 'Bu işlemin sisteme geçip geçmediği henüz bilinmiyor.'
                  : 'Bu işlem sisteme geçmedi. Kaldırırsanız bir daha gösterilmez.',
              'Kaldır');
          if (!ok) return;
        }
        if (!await exitJournal.dismiss(i.id)) _snack(_notRemoved);
      });

  Widget _exitCard(ExitIntent i) {
    final busy = _busy.contains(i.id);
    final other = _otherUser(i.username);
    return _card(
      key: ValueKey('exit-${i.id}'),
      plate: PlateBadge(i.plate, foreign: i.foreign, countryCode: i.countryCode),
      title: '${i.summary} · ${_when(i.createdAt)}',
      text: i.explanation,
      other: other,
      busy: busy,
      buttons: [
        TextButton(onPressed: busy ? null : () => _dismissExit(i), child: const Text('Kaldır')),
        if (i.state == ExitState.unknown)
          FilledButton(style: _small, onPressed: busy ? null : () => _checkExit(i), child: const Text('Şimdi kontrol et')),
        if (i.state == ExitState.notSaved && i.retryable)
          _write((ro) => FilledButton(
              style: _small,
              onPressed: busy || ro ? null : () => _retryExit(i),
              child: Text(i.kind == ExitKind.checkOut ? 'Ödemeyi kaydet' : 'Kaçak kaydet'))),
      ],
    );
  }

  // --- Gönderilemeyen giriş ---
  Future<void> _retryUnsent(UnsentEntry u) => _run(u.id, () async {
        if (!await entryQueue.requeue(u)) _snack('${formatPlate(u.entry.plate)} şu an gönderilemedi. Biraz sonra yeniden basın.');
      });

  Future<void> _dismissUnsent(UnsentEntry u) => _run(u.id, () async {
        if (!u.alreadyInside &&
            !await _ask('Listeden kaldırılsın mı?', 'Bu giriş sisteme geçmedi. Kaldırırsanız bir daha gösterilmez.', 'Kaldır')) {
          return;
        }
        if (!await unsentEntries.dismiss(u)) _snack(_notRemoved);
      });

  Widget _unsentCard(UnsentEntry u) {
    final e = u.entry;
    final busy = _busy.contains(u.id);
    return _card(
      key: ValueKey('unsent-${u.id}'),
      plate: PlateBadge(e.plate, foreign: e.foreign, countryCode: e.foreignCountryCode),
      title: 'Giriş · ${_when(e.createdAt)}',
      text: u.reason,
      other: _otherUser(e.username),
      busy: busy,
      buttons: [
        TextButton(onPressed: busy ? null : () => _dismissUnsent(u), child: const Text('Kaldır')),
        if (u.canRetry)
          _write((ro) => FilledButton(
              style: _small, onPressed: busy || ro ? null : () => _retryUnsent(u), child: const Text('Yeniden gönder'))),
      ],
    );
  }

  // --- Kuyruktaki giriş ---
  Future<void> _deleteQueued(PendingEntry e) => _run(e.requestId, () async {
        final ok = await _ask(
            'Bekleyen giriş silinsin mi?', '${formatPlate(e.plate)} girişi sisteme gönderilmeyecek.', 'Sil');
        if (!ok) return;
        switch (await entryQueue.discard(e.requestId)) {
          case DiscardResult.done:
            _snack('${formatPlate(e.plate)} girişi silindi.');
          case DiscardResult.sending:
            _snack('Bu giriş şu an gönderiliyor, silinemedi.');
          case DiscardResult.writeFailed:
            _snack(_notRemoved);
        }
      });

  Widget _queuedCard(PendingEntry e) {
    final busy = _busy.contains(e.requestId);
    final old = entryQueue.needsDecision(e);
    final other = _otherUser(e.username);
    return _card(
      key: ValueKey('queued-${e.requestId}'),
      plate: PlateBadge(e.plate, foreign: e.foreign, countryCode: e.foreignCountryCode),
      title: 'Giriş · ${_when(e.createdAt)}',
      text: old
          ? 'Bu giriş bir günden eski. Araç hâlâ buradaysa “Şimdi gönder”e, gittiyse “Sil”e basın. '
              'Gönderirseniz giriş saati şimdiki saat olur.'
          : 'Bağlantı gelince kendiliğinden gönderilecek. Beklemeniz yeterli.',
      other: other,
      busy: busy,
      buttons: [
        TextButton(onPressed: busy ? null : () => _deleteQueued(e), child: const Text('Sil')),
        if (old)
          _write((ro) => FilledButton(
              style: _small,
              onPressed: busy || ro ? null : () => entryQueue.confirmOld(e.requestId),
              child: const Text('Şimdi gönder'))),
      ],
    );
  }

  // --- Ortak görünüm ---
  static final ButtonStyle _small = FilledButton.styleFrom(minimumSize: const Size(BpSize.tap, BpSize.tap));

  Widget _write(Widget Function(bool readOnly) b) => ReadOnlyGate(builder: (_, ro) => b(ro));

  static String? _otherUser(String? username) => AppConstants.isMine(username) ? null : username;

  /// Bugünse "14:32", değilse "22 Ara 14:32".
  static String _when(DateTime utc) {
    final t = utc.toLocal(), n = DateTime.now();
    final today = t.year == n.year && t.month == n.month && t.day == n.day;
    return today ? formatHm(t) : '${formatDayMonth(t)} ${formatHm(t)}';
  }

  /// [other]: kayıt başka görevlinin. Bu kullanıcı onu gönderemez (tahsilat yanlış kişiye yazılır) ve silemez;
  /// yalnızca kime ait olduğu gösterilir.
  Widget _card({
    required Key key,
    required Widget plate,
    required String title,
    required String text,
    required String? other,
    required bool busy,
    required List<Widget> buttons,
  }) {
    final c = context.bp;
    return Card(
      key: key,
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [plate, Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))],
            ),
            const SizedBox(height: 8),
            Text(other == null ? text : '$other bu telefonda giriş yapınca tamamlanacak. Sizin bir şey yapmanız gerekmiyor.',
                style: TextStyle(fontSize: 16, height: 1.3, color: other == null ? null : c.text2)),
            const SizedBox(height: 4),
            Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                if (busy) const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5)),
                if (other == null) ...buttons,
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 8),
        child: Text(title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: context.bp.text2)),
      );

  static (List<T>, List<T>) _split<T>(List<T> all, String? Function(T) owner) => (
        [for (final x in all) if (AppConstants.isMine(owner(x))) x],
        [for (final x in all) if (!AppConstants.isMine(owner(x))) x],
      );

  @override
  Widget build(BuildContext context) {
    final c = context.bp;
    return Scaffold(
      backgroundColor: c.bg,
      body: Column(
        children: [
          BpHeader(
            padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
            child: Row(
              children: [
                IconButton(tooltip: 'Geri', icon: const Icon(Icons.arrow_back), onPressed: () => Navigator.maybePop(context)),
                const Text('Bekleyen kayıtlar', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              ],
            ),
          ),
          Expanded(
            child: ListenableBuilder(
              listenable: Attention.changes,
              builder: (context, _) {
                final (exits, otherExits) = _split(Attention.exits, (i) => i.username);
                final (unsent, otherUnsent) = _split(unsentEntries.items.value, (u) => u.entry.username);
                final (queued, otherQueued) = _split(entryQueue.items.value, (e) => e.username);
                final others = [
                  ...otherExits.map(_exitCard),
                  ...otherUnsent.map(_unsentCard),
                  ...otherQueued.map(_queuedCard),
                ];
                if (exits.isEmpty && unsent.isEmpty && queued.isEmpty && others.isEmpty) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text('Bekleyen kayıt yok. Bütün işlemler tamam.',
                          textAlign: TextAlign.center, style: TextStyle(fontSize: 17, color: c.text2)),
                    ),
                  );
                }
                return ListView(
                  padding: const EdgeInsets.all(BpSize.screenPad),
                  children: [
                    if (exits.isNotEmpty) ...[_section('ÖDEME VE KAÇAK'), ...exits.map(_exitCard)],
                    if (unsent.isNotEmpty) ...[_section('GÖNDERİLEMEYEN GİRİŞLER'), ...unsent.map(_unsentCard)],
                    if (queued.isNotEmpty) ...[_section('GÖNDERİLMEYİ BEKLEYEN GİRİŞLER'), ...queued.map(_queuedCard)],
                    if (others.isNotEmpty) ...[_section('BAŞKA GÖREVLİNİN KAYITLARI'), ...others],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

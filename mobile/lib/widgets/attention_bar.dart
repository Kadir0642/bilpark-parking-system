import 'dart:async';
import 'package:material_ui/material_ui.dart';
import '../core/api_client.dart' show navigatorKey;
import '../core/constants.dart';
import '../core/durable_store.dart';
import '../core/entry_queue.dart';
import '../core/exit_journal.dart';
import '../core/theme.dart';
import '../core/unsent_entries.dart';
import '../screens/attention_screen.dart';

/// Görevlinin bakması gereken kayıtlar: gönderilemeyen girişler, 24 saati geçmiş bekleyen girişler ve sonucu
/// kesinleşmemiş ödeme/kaçak işlemleri.
class Attention {
  Attention._();

  /// Oturum açıkken true (MainContainer yönetir): plakalar giriş ekranında gösterilmez.
  static final ValueNotifier<bool> active = ValueNotifier(false);

  /// Liste ekranı açıkken bant gizlenir.
  static final ValueNotifier<bool> screenOpen = ValueNotifier(false);

  static final Listenable changes = Listenable.merge([
    active,
    screenOpen,
    unsentEntries.items,
    entryQueue.items,
    exitJournal.items,
    DurableList.writeFailed,
  ]);

  static List<PendingEntry> get oldEntries => entryQueue.items.value
      .where((e) => entryQueue.needsDecision(e) && AppConstants.isMine(e.username))
      .toList();

  static List<ExitIntent> get exits => exitJournal.items.value
      .where((i) => i.state != ExitState.waiting && i.state != ExitState.sending)
      .toList();

  /// Bant metni; gösterilecek bir şey yoksa null. Yalnızca bu görevlinin kayıtları sayılır: başkasının bekleyen
  /// kaydı için yapabileceği bir şey yoktur.
  static String? text() {
    final own = exits.where((i) => AppConstants.isMine(i.username));
    final checking = own.where((i) => i.state == ExitState.unknown).length;
    final unsent = unsentEntries.items.value.where((u) => AppConstants.isMine(u.entry.username)).length;
    final todo = unsent + oldEntries.length + own.length - checking;
    if (DurableList.writeFailed.value) {
      return 'Bir kayıt telefona yazılamadı. Lütfen uygulamayı açık tutun.';
    }
    if (todo > 0) return 'Bakmanız gereken $todo kayıt var';
    if (checking > 0) return '$checking işlemin sonucu kontrol ediliyor';
    return null;
  }

  static Future<void> open() async {
    if (screenOpen.value) return;
    await navigatorKey.currentState?.push(MaterialPageRoute<void>(builder: (_) => const AttentionScreen()));
  }
}

/// Bütün ekranların üstünde duran ince bant (Navigator'ın dışında): görevli hangi ekranda olursa olsun görür.
/// Görünürken durum çubuğu boşluğunu bant üstlenir.
class AttentionHost extends StatefulWidget {
  final Widget child;
  const AttentionHost({super.key, required this.child});

  @override
  State<AttentionHost> createState() => _AttentionHostState();
}

class _AttentionHostState extends State<AttentionHost> {
  Timer? _minute;

  @override
  void initState() {
    super.initState();
    Attention.changes.addListener(_changed);
    // Bekleyen giriş 24 saati geçebilir; diske yazılamayan liste yeniden yazılır
    _minute = Timer.periodic(const Duration(minutes: 1), (_) {
      if (DurableList.writeFailed.value) unawaited(DurableList.retryFailed());
      _changed();
    });
  }

  @override
  void dispose() {
    _minute?.cancel();
    Attention.changes.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = context.bp;
    final text = Attention.active.value && !Attention.screenOpen.value ? Attention.text() : null;
    return Column(
      children: [
        if (text == null)
          const SizedBox.shrink()
        else
          Material(
            color: c.warningSoft,
            child: InkWell(
              onTap: Attention.open,
              child: SafeArea(
                bottom: false,
                child: Container(
                  constraints: const BoxConstraints(minHeight: BpSize.tap),
                  decoration: BoxDecoration(border: Border(bottom: BorderSide(color: c.warning))),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Row(
                    children: [
                      Icon(Icons.assignment_outlined, size: 22, color: c.onWarningSoft),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Semantics(
                          liveRegion: true,
                          child: Text(text,
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.onWarningSoft)),
                        ),
                      ),
                      Icon(Icons.chevron_right, color: c.onWarningSoft),
                    ],
                  ),
                ),
              ),
            ),
          ),
        Expanded(child: MediaQuery.removePadding(context: context, removeTop: text != null, child: widget.child)),
      ],
    );
  }
}

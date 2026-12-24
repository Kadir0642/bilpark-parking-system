import 'package:material_ui/material_ui.dart';
import '../core/format.dart';
import '../core/live_sync.dart';
import '../core/street_feed.dart';
import '../core/theme.dart';

/// Liste canlı değilse hangi saatten kaldığını söyler: telefonda saklanan liste gösteriliyorken ya da bağlantı
/// kopukken. Liste canlıysa hiçbir şey çizmez.
class StaleListNote extends StatelessWidget {
  final StreetFeed feed;
  final EdgeInsetsGeometry padding;

  const StaleListNote({super.key, required this.feed, this.padding = EdgeInsets.zero});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([feed.restoredAsOf, feed.known, liveSync.status]),
      builder: (context, _) {
        final stale = feed.restoredAsOf.value != null || liveSync.status.value == LiveStatus.offline;
        final t = feed.asOf;
        if (!stale || t == null) return const SizedBox.shrink();
        final c = context.bp;
        return Padding(
          padding: padding,
          child: Container(
            key: const ValueKey('staleList'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: c.warningSoft,
              border: Border.all(color: c.warning),
              borderRadius: BorderRadius.circular(BpSize.rSm),
            ),
            child: Row(
              children: [
                Icon(Icons.schedule, size: 22, color: c.onWarningSoft),
                const SizedBox(width: 10),
                Expanded(
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: 'Liste ${formatHm(t)} saatine ait.', style: const TextStyle(fontWeight: FontWeight.w800)),
                      const TextSpan(text: ' Bağlantı gelince kendiliğinden yenilenir.'),
                    ]),
                    style: TextStyle(fontSize: 15, height: 1.3, color: c.onWarningSoft),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

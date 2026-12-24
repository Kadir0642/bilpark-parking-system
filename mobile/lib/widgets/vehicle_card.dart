import 'package:material_ui/material_ui.dart';
import '../core/exit_journal.dart';
import '../core/format.dart';
import '../core/plate.dart';
import '../core/spot_store.dart';
import '../core/tariff.dart';
import '../core/theme.dart';
import '../core/vehicle_types.dart';
import 'plate_badge.dart';
import 'status_badge.dart';

/// Cadde ekranındaki tek araç kartı. Yalnızca kendi satırı, süren işlemi, tarife ya da [clock] değişince çizilir.
class VehicleCard extends StatelessWidget {
  static const Duration _longStay = Duration(hours: 3);

  final SpotRow vehicle;

  /// Bu kalış için süren ya da sonucu beklenen işlem.
  final ExitIntent? open;

  /// Geçen süre ve tahmini ücret için yarım dakikada bir değişir.
  final Listenable clock;
  final VoidCallback? onTap;

  const VehicleCard({super.key, required this.vehicle, this.open, required this.clock, this.onTap});

  /// Tarifeden canlı tahmin; tarife yoksa null.
  static double? estimate(String type, DateTime entry) {
    final t = TariffStore.current.value;
    return t == null ? null : estimateFee(t, type, entry, DateTime.now()).fee;
  }

  /// Testler için: çizilen kart sayısı.
  @visibleForTesting
  static int builds = 0;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: Listenable.merge([clock, TariffStore.current]), builder: (context, _) => _card(context));

  Widget _card(BuildContext context) {
    builds++;
    final c = context.bp;
    final plate = '${vehicle['currentPlate'] ?? '-'}';
    final entry = DateTime.tryParse('${vehicle['entryTime']}')?.toLocal(); // bozuk satır kartı düşürmesin
    final inside = entry == null ? null : DateTime.now().difference(entry);
    final isLong = inside != null && inside >= _longStay;
    final open = this.open;
    final isPending = open != null;
    final isSub = vehicle['hasSubscription'] == true;
    final debt = vehicle['accumulatedDebt'];
    final est = isSub ? 0.0 : entry == null ? null : estimate((vehicle['currentType'] ?? 'SMALL').toString(), entry);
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
            onTap: onTap,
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
}

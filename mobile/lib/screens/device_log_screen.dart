import 'package:material_ui/material_ui.dart';
import '../core/error_log.dart';
import '../core/format.dart';
import '../core/local_trace.dart';
import '../core/theme.dart';
import '../widgets/bp_header.dart';

/// Yalnızca bu telefonda duran kayıtlar: görevlinin sildiği işlemlerin izi ve son uygulama hataları.
class DeviceLogScreen extends StatefulWidget {
  const DeviceLogScreen({super.key});

  @override
  State<DeviceLogScreen> createState() => _DeviceLogScreenState();
}

class _DeviceLogScreenState extends State<DeviceLogScreen> {
  @override
  void initState() {
    super.initState();
    localTrace.load();
    errorLog.load();
  }

  static String _when(DateTime utc) {
    final t = utc.toLocal();
    return '${formatDayMonth(t)} ${formatHm(t)}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.bp;
    Widget section(String t) => Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 8),
        child: Text(t, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text2)));
    Widget row(String title, String text) => Card(
          margin: const EdgeInsets.only(bottom: 8),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                if (text.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(text, style: TextStyle(fontSize: 14, color: c.text2)),
                ],
              ],
            ),
          ),
        );
    Widget none(String t) =>
        Padding(padding: const EdgeInsets.only(bottom: 16), child: Text(t, style: TextStyle(fontSize: 15, color: c.text2)));

    return Scaffold(
      backgroundColor: c.bg,
      body: Column(
        children: [
          BpHeader(
            padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
            child: Row(
              children: [
                IconButton(tooltip: 'Geri', icon: const Icon(Icons.arrow_back), onPressed: () => Navigator.maybePop(context)),
                const Text('Telefon kayıtları', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              ],
            ),
          ),
          Expanded(
            child: ListenableBuilder(
              listenable: Listenable.merge([localTrace.items, errorLog.items]),
              builder: (context, _) => ListView(
                padding: const EdgeInsets.all(BpSize.screenPad),
                children: [
                  section('SİLİNEN İŞLEMLER'),
                  if (localTrace.items.value.isEmpty) none('Silinen işlem yok.'),
                  for (final t in localTrace.items.value)
                    row('${formatPlate(t.plate)} · ${_when(t.at)}', '${t.text}${t.username == null ? '' : ' · ${t.username}'}'),
                  section('SON UYGULAMA HATALARI'),
                  if (errorLog.items.value.isEmpty) none('Hata kaydı yok.'),
                  for (final e in errorLog.items.value)
                    row('${_when(e.at)}${e.version == null ? '' : ' · sürüm ${e.version}'}',
                        e.where.isEmpty ? e.what : '${e.what}\n${e.where}'),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

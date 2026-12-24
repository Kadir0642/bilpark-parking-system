import 'package:material_ui/material_ui.dart';
import '../core/theme.dart';

/// Uygulama yeniden açılıp oturum kaldığı yerden sürdüğünde bütün sekmelerin üstünde durur: telefon elden ele
/// geçmiş olabilir. "Ben değilim" giriş ekranına döner, "Evet, benim" şeridi kapatır.
class SessionOwnerBar extends StatelessWidget {
  final String user;
  final bool leaving;
  final VoidCallback onNotMe;
  final VoidCallback onConfirm;

  const SessionOwnerBar(
      {super.key, required this.user, required this.leaving, required this.onNotMe, required this.onConfirm});

  @override
  Widget build(BuildContext context) {
    final c = context.bp;
    const style = TextStyle(fontSize: 16, fontWeight: FontWeight.w700);
    return Material(
      color: c.primarySoft,
      child: SafeArea(
        bottom: false,
        child: Container(
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: c.border))),
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.person_outline, size: 26, color: c.onPrimarySoft),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Semantics(
                      liveRegion: true,
                      child: Text.rich(
                        TextSpan(children: [
                          const TextSpan(text: 'Açık oturum: '),
                          TextSpan(text: user, style: const TextStyle(fontWeight: FontWeight.w800)),
                        ]),
                        style: TextStyle(fontSize: 18, color: c.onPrimarySoft),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(minimumSize: const Size(BpSize.tap, BpSize.tap), textStyle: style),
                      onPressed: leaving ? null : onNotMe,
                      child: Text(leaving ? 'Çıkılıyor…' : 'Ben değilim'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size(BpSize.tap, BpSize.tap), textStyle: style),
                      onPressed: leaving ? null : onConfirm,
                      child: const Text('Evet, benim'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

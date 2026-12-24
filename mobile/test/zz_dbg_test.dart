import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/live_sync.dart';
import 'fake_backend.dart';
import 'shell.dart';
void main() {
  testWidgets('dbg', (t) async {
    final s = FakeBackend();
    await withShell(t, s, () async {
      await loggedIn('ayse.k');
      liveSync.status.addListener(() => debugPrint('ST ${liveSync.status.value}'));
      await launch(t);
      debugPrint('REQ ${s.requests}');
      debugPrint('streaming ${s.streaming} v=${liveSync.version}');
      s.enter('34AAA100');
      await pumpFor(t, 500);
      debugPrint('v=${liveSync.version} ${platesOf(t)}');
      s.dropStreams();
      for (var i = 0; i < 6; i++) { await t.pump(const Duration(seconds: 1)); }
      debugPrint('REQ ${s.requests} ${liveSync.status.value}');
    });
  });
}

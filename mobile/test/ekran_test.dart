// Ekran görüntüsü üretir; doğrulama yapmaz, sıradan koşuda atlanır.
//   flutter test test/ekran_test.dart --dart-define=EKRAN_DIR=<klasör>
import 'dart:io';
import 'dart:ui' as ui;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/tariff.dart';
import 'package:bilpark/widgets/attention_bar.dart';
import 'durability_support.dart';
import 'fake_backend.dart';
import 'shell.dart';

const _dir = String.fromEnvironment('EKRAN_DIR');

Future<void> _fonts() async {
  final root = Platform.environment['FLUTTER_ROOT'] ?? 'C:/src/flutter';
  final dir = '$root/bin/cache/artifacts/material_fonts';
  Future<void> load(String family, List<String> files) async {
    final l = FontLoader(family);
    for (final f in files) {
      l.addFont(Future.value(ByteData.sublistView(File('$dir/$f').readAsBytesSync())));
    }
    await l.load();
  }

  await load('Roboto', [for (final w in ['regular', 'medium', 'bold', 'black']) 'roboto-$w.ttf']);
  await load('MaterialIcons', ['materialicons-regular.otf']);
}

Future<void> _shot(WidgetTester t, String name) async {
  final view = t.binding.renderViews.first;
  await t.runAsync(() async {
    final layer = view.debugLayer! as OffsetLayer;
    final image = await layer.toImage(view.paintBounds, pixelRatio: 1);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    File('$_dir/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
  });
}

void main() {
  testWidgets('ekranlar', (t) async {
    await _fonts();
    final now = DateTime.now();
    final s = FakeBackend()
      ..enter('34ABC123', at: now.subtract(const Duration(minutes: 42)))
      ..enter('06XYZ789', side: 'RIGHT', at: now.subtract(const Duration(hours: 1, minutes: 5)))
      ..enter('16KLM456', at: now.subtract(const Duration(hours: 2)), sub: true)
      ..enter('35DEF321', side: 'RIGHT', at: now.subtract(const Duration(minutes: 12)), debt: 70);
    s.enter('41TST001');
    s.leave('41TST001', by: 'ayse.k');
    await withOfficer(t, s, () async {
      TariffStore.applyPayload({
        'id': 1, 'freeMinutes': 5, 'paidStart': '08:00', 'paidEnd': '24:00', //
        'small': {'firstHour': 25, 'extraHour': 15}, 'large': {'firstHour': 50, 'extraHour': 30},
      });
      await pumpFor(t, 500);
      await _shot(t, '1-yeniden-acilis-ana-sayfa');
      await t.tap(find.text('Cadde'));
      await pumpFor(t, 800);
      await _shot(t, '2-yeniden-acilis-cadde');
      await t.tap(find.text('Evet, benim'));
      await t.tap(find.text('Ana sayfa'));
      await pumpFor(t, 800);
      await _shot(t, '3-onaydan-sonra-ana-sayfa');
      await elapse(t, s, const Duration(seconds: 4));

      s.online = false;
      s.dropStreams();
      await kill(t);
      await launch(t);
      await elapse(t, s, const Duration(seconds: 25));
      await _shot(t, '4-internetsiz-acilis-ana-sayfa');
      await t.tap(find.text('Cadde'));
      await pumpFor(t, 500);
      mapOf(t).checkInVehicle('34QQQ001', 'SMALL', 'LEFT');
      await elapse(t, s, const Duration(seconds: 6));
      await _shot(t, '5-internetsiz-cadde-bekleyen-giris');
      await t.tap(find.text('Ben değilim'));
      await pumpFor(t, 600);
      await _shot(t, '6-internetsiz-ben-degilim');
      await t.tap(find.text('Vazgeç'));
      await pumpFor(t, 500);
      s.online = true;
      await elapse(t, s, const Duration(seconds: 40));

      await entryQueue.enqueue(entryOf('34QQQ002', user: 'mehmet.t'));
      Attention.open();
      await pumpFor(t, 800);
      await _shot(t, '7-baska-gorevlinin-kaydi');
    });
    final old = FakeBackend(modern: false);
    for (var i = 0; i < 60; i++) {
      old.enter('34AAA${100 + i}');
      old.leave('34AAA${100 + i}', by: i < 30 ? 'ayse.k' : 'mehmet.t');
    }
    await withOfficer(t, old, () async {
      await t.tap(find.text('Evet, benim'));
      await pumpFor(t, 500);
      await _shot(t, '8-eski-sunucu-eksik-olabilir');
    });
    final fresh = FakeBackend()..online = false;
    await withOfficer(t, fresh, () async {
      await t.tap(find.text('Cadde'));
      await elapse(t, fresh, const Duration(seconds: 20));
      await _shot(t, '9-liste-hic-alinamadi');
    });
  }, skip: _dir.isEmpty);
}

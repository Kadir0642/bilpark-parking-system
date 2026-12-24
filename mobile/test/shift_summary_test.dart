// Teslim edilecek nakit ve kaçaklar: yeni sunucuda sunucu toplamı, eski sunucuda bugünkü hesap ve "eksik olabilir" notu.
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'fake_backend.dart';
import 'shell.dart';

/// [n] çıkış; ilk [mine] tanesi (en eskiler) Ayşe'nin, her biri 50 ₺ nakit.
void _exits(FakeBackend s, int n, {required int mine, String type = 'EXITED'}) {
  for (var i = 0; i < n; i++) {
    s.enter('34AAA${100 + i}');
    s.leave('34AAA${100 + i}', by: i < mine ? 'ayse.k' : 'mehmet.t', type: type);
  }
}

const _note = 'Bu rakamlar eksik olabilir';

void main() {
  testWidgets('yeni sunucu: 60 çıkışlı günde nakit tam; not yok, geçmiş listesi indirilmez', (t) async {
    final s = FakeBackend();
    _exits(s, 60, mine: 20);
    await withOfficer(t, s, () async {
      expect(find.text('₺1000'), findsWidgets); // 20 x 50
      expect(find.textContaining(_note), findsNothing);
      expect(s.count('GET /parking/history'), 0);
    });
  });

  testWidgets('eski sunucu (404): eski hesap sürer; 50 kayıt geldiyse eksik olabileceği yazar, yeni uç hemen yeniden sorulmaz', (t) async {
    final s = FakeBackend(modern: false);
    _exits(s, 60, mine: 20);
    await withOfficer(t, s, () async {
      expect(find.text('₺500'), findsWidgets); // en eski 10 kayıt listede yok: gerçekten eksik
      expect(find.textContaining(_note), findsOneWidget);
      await t.fling(find.text('Vardiya özeti'), const Offset(0, 400), 1000); // aşağı çekip yenile
      await elapse(t, s, const Duration(seconds: 3));
      expect(s.count('GET /me/summary'), 1);
      expect(s.count('GET /parking/history'), 2);
    });
  });

  testWidgets('eski sunucu, 50\'den az kayıt: rakam tam, not yok', (t) async {
    final s = FakeBackend(modern: false);
    _exits(s, 12, mine: 4);
    await withOfficer(t, s, () async {
      expect(find.text('₺200'), findsWidgets);
      expect(find.textContaining(_note), findsNothing);
    });
  });

  for (final modern in [true, false]) {
    testWidgets('Kaçaklar, ${modern ? 'yeni sunucu: süzgeçten eksiksiz gelir' : 'eski sunucu: karışık 50 kayıt süzülür ve eksik olabileceği yazar'}', (t) async {
      final s = FakeBackend(modern: modern);
      _exits(s, 3, mine: 0, type: 'RUNAWAY'); // en eski üç kayıt
      _exits(s, 55, mine: 0);
      s.enter('34KCK001');
      s.leave('34KCK001', type: 'RUNAWAY');
      await withOfficer(t, s, () async {
        await t.tap(find.text('Kaçaklar'));
        await elapse(t, s, const Duration(seconds: 2));
        expect(find.text('34 KCK 001'), findsOneWidget);
        expect(find.textContaining('${modern ? 4 : 1} araç'), findsOneWidget);
        expect(find.textContaining('Liste eksik olabilir'), modern ? findsNothing : findsOneWidget);
      });
    });
  }

  testWidgets('borcu ödenmiş kaçak açık borca girmez', (t) async {
    final s = FakeBackend();
    _exits(s, 2, mine: 0, type: 'RUNAWAY');
    s.records.first['debtPaid'] = true;
    await withOfficer(t, s, () async {
      await t.tap(find.text('Kaçaklar'));
      await elapse(t, s, const Duration(seconds: 2));
      expect(find.textContaining('1 araç'), findsOneWidget);
    });
  });
}

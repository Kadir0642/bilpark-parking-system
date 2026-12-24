// Ödeme ve kaçak günlüğü: onaylanan işlem iz bırakmadan kaybolmaz, belirsiz sonuç sunucudan sorulur,
// hiçbir işlem kendiliğinden ikinci kez gönderilmez.
import 'dart:async';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/durable_store.dart';
import 'package:bilpark/core/exit_journal.dart';
import 'package:bilpark/core/local_trace.dart';
import 'durability_support.dart';

const _entry = '2026-12-24T09:00:00.123456';

/// Sahte sunucu: içerideki araç, kapanış kayıtları ve POST davranışı testten verilir.
class _Server {
  Map<String, dynamic>? inside = {'plate': '34ABC123', 'entryTime': _entry, 'fee': 50.0};
  List<Map<String, dynamic>> records = [];
  bool reachable = true;
  final posts = <String>[];
  Future<dynamic> Function()? onPost;

  /// Çıkışı sunucuda işler (yanıt ulaşsa da ulaşmasa da).
  void process({String status = 'PAID', String by = 'ayse'}) {
    records.add({
      'licensePlate': '34ABC123', 'entryTime': inside!['entryTime'], 'exitTime': '2026-12-24T10:32:00',
      'status': status, 'fee': 50.0, 'paymentMethod': 'CASH', 'collectedByUsername': by,
    });
    inside = null;
  }

  Future<dynamic> post(String path, Map<String, String> q) async {
    posts.add('$path ${q['plate']} ${q['paymentMethod']}');
    return onPost!();
  }

  Future<dynamic> get(String path, Map<String, String> q) async {
    if (!reachable) throw const ApiException(null, 'NETWORK', 'yok');
    if (path == '/parking/fee-preview') {
      if (inside == null) throw const ApiException(404, 'VEHICLE_NOT_FOUND', 'içeride değil');
      return inside;
    }
    if (records.isEmpty) throw const ApiException(404, 'NOT_FOUND', 'kayıt yok');
    return records;
  }

  ExitJournal journal() => ExitJournal(post: post, get: get, trace: LocalTraceLog());
}

ExitIntent _pay({ExitKind kind = ExitKind.checkOut}) => ExitIntent(
    kind: kind, plate: '34ABC123', method: kind == ExitKind.checkOut ? 'CASH' : null, amount: 50, spotId: 7,
    entryTime: _entry, username: 'ayse');

Future<dynamic> _timeout() async => throw const ApiException(null, 'TIMEOUT', 'yanıt yok');

void main() {
  late _Server server;
  setUp(() {
    freshPhone();
    AppConstants.currentUser = 'ayse';
    server = _Server();
  });

  group('Ölçüt 3: süreç ölümü', () {
    test('geri alma süresinde ölürse: "sonucu belirsiz" olarak döner, sunucuya sorulur, ASLA kendiliğinden gönderilmez', () {
      for (final kind in ExitKind.values) {
        fakeAsync((async) {
          freshPhone();
          final s = _Server();
          s.journal().begin(_pay(kind: kind));
          async.elapse(const Duration(seconds: 2)); // 5 sn dolmadan
          killProcess();

          final after = s.journal();
          after.load();
          async.flushMicrotasks();
          final i = after.items.value.single;
          expect(i.state, ExitState.unknown);
          expect((i.plate, i.kind, i.amount, i.spotId, i.entryTime), ('34ABC123', kind, 50.0, 7, _entry));

          s.posts.clear(); // ölen sürecin sahte zamanlayıcısı bu sürece ait değil
          s.onPost = () async => fail('kendiliğinden gönderildi');
          after.checkOpen();
          async.flushMicrotasks();
          // Araç hâlâ içeride: kaydedilmediği KESİNLEŞTİ, karar görevlinin
          expect(after.items.value.single.state, ExitState.notSaved);
          expect(after.items.value.single.retryable, isTrue);
          after.stop();
        });
      }
    });

    test('istek yoldayken ölürse ve sunucu işlemişse: doğrulanır ve kapanır', () async {
      server.onPost = () => Completer<void>().future;
      final j = server.journal();
      final i = _pay();
      await j.begin(i);
      unawaited(j.sendNow(i.id));
      await Future<void>.delayed(Duration.zero);
      server.process();
      killProcess();

      final after = server.journal();
      await after.load();
      expect(after.items.value.single.state, ExitState.unknown);
      final events = <ExitEvent>[];
      after.events.listen(events.add);
      await after.checkOpen();
      await Future<void>.delayed(Duration.zero);
      expect(after.items.value, isEmpty);
      expect(events.single.kind, ExitEventKind.confirmed);
      expect(server.posts, hasLength(1));
      j.stop();
    });

    test('günlük geri alma süresi BAŞLAMADAN yazılır; yazılamazsa bu bildirilir ama işlem sürer', () async {
      final wrote = Completer<bool>();
      DurableList.writeOverride = (_, _) => wrote.future;
      final j = server.journal();
      final begun = j.begin(_pay());
      await Future<void>.delayed(Duration.zero);
      wrote.complete(false);
      expect(await begun, isFalse);
      expect(j.waiting, hasLength(1));
      j.stop();
    });

    test('kesin sonuçla kapanır: 2xx sonrası ve geri alınca diskte iz kalmaz', () async {
      server.onPost = () async => {'fee': 50};
      final j = server.journal();
      final a = _pay();
      await j.begin(a);
      await j.sendNow(a.id);
      expect(await onDisk(ExitJournal.prefsKey), '[]');

      final b = _pay();
      await j.begin(b);
      expect(await onDisk(ExitJournal.prefsKey), contains(b.id));
      expect(await j.undo(b.id), isTrue);
      expect(await onDisk(ExitJournal.prefsKey), '[]');
      expect(server.posts, hasLength(1));
    });
  });

  group('Ölçüt 5: belirsiz sonuç', () {
    test('zaman aşımı: "kaydedilmedi" denmez; sunucu işlemişse doğrulanıp kapanır, ikinci istek gitmez', () {
      fakeAsync((async) {
        server.onPost = () {
          server.process(); // sunucu işledi, yanıt yolda kayboldu
          return _timeout();
        };
        final j = server.journal();
        final events = <ExitEvent>[];
        j.events.listen(events.add);
        j.begin(_pay());
        async.elapse(const Duration(seconds: 6));
        expect(events.single.intent.state, ExitState.unknown);
        expect(events.single.intent.message, isNull); // "kaydedilmedi" iddiası yok
        async.elapse(const Duration(seconds: 5));
        expect(events.last.kind, ExitEventKind.confirmed);
        expect(j.items.value, isEmpty);
        expect(server.posts, hasLength(1));
      });
    });

    test('502 ve bağlantı kopması da belirsizdir; sunucuya ulaşılamadıkça öyle kalır, bağlantı gelince çözülür', () {
      for (final ex in const [ApiException(502, null, 'x'), ApiException(null, 'NETWORK', 'x')]) {
        fakeAsync((async) {
          freshPhone();
          final s = _Server()
            ..reachable = false
            ..onPost = () async => throw ex;
          final j = s.journal();
          j.begin(_pay());
          async.elapse(const Duration(minutes: 5));
          expect(j.items.value.single.state, ExitState.unknown);
          expect(s.posts, hasLength(1));
          s.reachable = true;
          j.checkOpen();
          async.flushMicrotasks();
          expect(j.items.value.single.state, ExitState.notSaved);
          expect(s.posts, hasLength(1));
          j.stop();
        });
      }
    });

    test('409 ALREADY_PROCESSED: başka görevli kapattıysa bunu söyler, "bizim" sayılmaz', () {
      fakeAsync((async) {
        server.onPost = () async {
          server.process(status: 'RUNAWAY', by: 'mehmet');
          throw const ApiException(409, 'ALREADY_PROCESSED', 'kapatıldı');
        };
        final j = server.journal();
        j.begin(_pay());
        async.elapse(const Duration(seconds: 7));
        final i = j.items.value.single;
        expect(i.state, ExitState.closedElsewhere);
        expect(i.message, allOf(contains('kaçak olarak'), contains('mehmet')));
      });
    });

    test('geç işlenen istek: "hâlâ içeride" dendikten sonra çıkış olayı gelirse kendiliğinden doğrulanır', () {
      fakeAsync((async) {
        server.onPost = _timeout;
        final j = server.journal();
        j.begin(_pay());
        async.elapse(const Duration(seconds: 10));
        expect(j.items.value.single.state, ExitState.notSaved);
        server.process();
        j.onVehicleEvent('34ABC123');
        async.elapse(const Duration(seconds: 1));
        expect(j.items.value, isEmpty);
      });
    });
  });

  group('görevlinin yeniden göndermesi', () {
    Future<ExitJournal> notSaved() async {
      server.onPost = () async => throw const ApiException(409, 'CONFLICT', 'kilit');
      final j = server.journal();
      final i = _pay();
      await j.begin(i);
      await j.sendNow(i.id);
      expect(j.items.value.single.state, ExitState.notSaved);
      server.posts.clear();
      server.onPost = () async => {'fee': 50};
      return j;
    }

    test('aynı kalış içerideyse gönderir ve kapanır', () async {
      final j = await notSaved();
      expect(await j.retry(j.items.value.single.id, confirmAmount: (_) async => fail('tutar aynı')), RetryOutcome.sent);
      expect(server.posts, hasLength(1));
      expect(j.items.value, isEmpty);
    });

    test('aynı plaka yeniden girmişse YENİ kalışı kapatmaz: hiçbir şey gönderilmez', () async {
      final j = await notSaved();
      server.process(by: 'mehmet');
      server.inside = {'plate': '34ABC123', 'entryTime': '2026-12-24T11:00:00', 'fee': 10.0};
      expect(await j.retry(j.items.value.single.id, confirmAmount: (_) async => true), RetryOutcome.resolved);
      expect(server.posts, isEmpty);
      expect(j.items.value.single.state, ExitState.closedElsewhere);
    });

    test('sunucu tutarı değişmişse sorar; onaylanmazsa göndermez', () async {
      final j = await notSaved();
      server.inside!['fee'] = 90.0;
      final id = j.items.value.single.id;
      double? asked;
      expect(await j.retry(id, confirmAmount: (f) async {
        asked = f;
        return false;
      }), RetryOutcome.cancelled);
      expect(asked, 90);
      expect(server.posts, isEmpty);
      expect(j.items.value.single.state, ExitState.notSaved);
    });

    test('sunucuya sorulamıyorsa göndermez', () async {
      final j = await notSaved();
      server.reachable = false;
      expect(await j.retry(j.items.value.single.id, confirmAmount: (_) async => true), RetryOutcome.unreachable);
      expect(server.posts, isEmpty);
    });
  });

  test('sonucu bilinmeyen işlem varken aynı kalış için ikinci işlem başlamaz; yeni kalış engellenmez', () async {
    server
      ..reachable = false
      ..onPost = _timeout;
    final j = server.journal();
    final i = _pay();
    await j.begin(i);
    await j.sendNow(i.id);
    expect(await j.begin(_pay()), isNull);
    expect(j.openFor('34ABC123', _entry), isNotNull);
    expect(j.openFor('34ABC123', '2026-12-24T15:00:00'), isNull);
    j.stop();
  });

  test('kaldırınca izi kalır; iz yazılamazsa kayıt durur', () async {
    server.onPost = () async => throw const ApiException(400, 'NO_SUBSCRIPTION', 'abonelik yok');
    final j = server.journal();
    final i = _pay();
    await j.begin(i);
    await j.sendNow(i.id);
    DurableList.writeOverride = (key, _) async => key != LocalTraceLog.prefsKey;
    expect(await j.dismiss(i.id), isFalse);
    expect(j.items.value, hasLength(1));
    DurableList.writeOverride = null;
    expect(await j.dismiss(i.id), isTrue);
    killProcess();
    final t = LocalTraceLog();
    await t.load();
    expect(t.items.value.single.text, contains('Ödeme ₺50 Nakit'));
  });
}

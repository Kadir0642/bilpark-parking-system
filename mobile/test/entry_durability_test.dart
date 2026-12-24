// Onaylanan giriş hiçbir yolda sessizce kaybolmaz: ret, süreç ölümü, disk hatası, sürekli hata alan kayıt, eski kayıt.
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/durable_store.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/local_trace.dart';
import 'package:bilpark/core/unsent_entries.dart';
import 'durability_support.dart';

EntryQueue _queue(Future<dynamic> Function(Map<String, String>) send, {DateTime Function()? now}) =>
    EntryQueue(send: send, now: now, trace: LocalTraceLog(), pacing: Duration.zero, rng: Random(1));

Never _fail(int? status, [String? code]) => throw ApiException(status, code, 'sunucu mesajı');

void main() {
  setUp(freshPhone);

  group('Ölçüt 1: reddedilen giriş', () {
    test('süreç ölse de "gönderilemeyenler"de plaka, saat ve nedeniyle durur; görevli kaldırınca gider, izi kalır', () async {
      final at = DateTime.now().toUtc().subtract(const Duration(minutes: 40));
      final q = _queue((_) async => _fail(403, 'FORBIDDEN'));
      await q.enqueue(entryOf('34AAA111', id: 'r1', at: at));
      await q.flush();
      expect(q.items.value, isEmpty);

      killProcess();
      final after = UnsentEntries();
      await after.load();
      final u = after.items.value.single;
      expect(u.entry.requestId, 'r1');
      expect(u.entry.plate, '34AAA111');
      expect(u.entry.createdAt, at);
      expect(u.reason, contains('Yöneticinize sorun'));

      final trace = LocalTraceLog();
      expect(await after.dismiss(u, trace: trace), isTrue);
      killProcess();
      final again = UnsentEntries();
      await again.load();
      expect(again.items.value, isEmpty);
      final t2 = LocalTraceLog();
      await t2.load();
      expect(t2.items.value.single.plate, '34AAA111');
    });

    test('kuyruktan silinmeden ÖNCE listeye yazılır: kuyruk yazılırken liste diskte hazırdır', () async {
      final writes = <String>[];
      final q = _queue((_) async => _fail(400, 'BAD_REQUEST'));
      await q.enqueue(entryOf('34AAA111'));
      DurableList.writeOverride = (key, value) async {
        writes.add('$key:${(jsonDecode(value) as List).length}');
        return true;
      };
      await q.flush();
      expect(writes, ['${UnsentEntries.prefsKey}:1', '${EntryQueue.prefsKey}:0']);
    });

    test('liste diske yazılamazsa kayıt kuyrukta kalır ve yeniden denenir', () async {
      final q = _queue((_) async => _fail(400));
      await q.enqueue(entryOf('34AAA111', id: 'r1'));
      DurableList.writeOverride = (key, value) async => key != UnsentEntries.prefsKey;
      await q.flush();
      expect(q.items.value.single.requestId, 'r1');
      expect(q.unsent.items.value, isEmpty);
      expect(q.hasScheduledFlush, isTrue);
      expect(DurableList.writeFailed.value, isTrue);
      q.cancelScheduled();
    });

    test('iki listede birden kalan kayıt (yazma ile silme arasında ölüm) sonradan kabul edilirse listeden de çıkar', () async {
      final e = entryOf('34AAA111', id: 'r1');
      final before = UnsentEntries();
      await before.add(UnsentEntry(entry: e, statusCode: 403, message: 'ret'));
      await _queue((_) async => null).enqueue(e);
      killProcess();
      final q = _queue((_) async => null);
      await q.load();
      await q.flush();
      expect(q.items.value, isEmpty);
      expect(q.unsent.items.value, isEmpty);
    });

    test('yeniden gönder: aynı requestId ve saatle kuyruğa döner, gönderilince listeden çıkar', () async {
      final sent = <Map<String, String>>[];
      var allow = false;
      final q = _queue((query) async => allow ? sent.add(query) : _fail(403));
      final e = entryOf('34AAA111', id: 'r1');
      await q.enqueue(e);
      await q.flush();
      allow = true;
      expect(await q.requeue(q.unsent.items.value.single), isTrue);
      await q.flush();
      expect(sent.single['checkInRequestId'], 'r1');
      expect(sent.single['clientEntryTime'], e.createdAt.toIso8601String());
      expect(q.items.value, isEmpty);
      expect(q.unsent.items.value, isEmpty);
    });

    test('409: ALREADY_PARKED kesindir (listeye, yeniden gönderilemez); CONFLICT geçicidir (kuyrukta kalır)', () async {
      final q = _queue((query) async => _fail(409, query['plate'] == '34AAA111' ? 'ALREADY_PARKED' : 'CONFLICT'));
      await q.enqueue(entryOf('34AAA111'));
      await q.enqueue(entryOf('34BBB222'));
      await q.flush();
      expect(q.unsent.items.value.single.entry.plate, '34AAA111');
      expect(q.unsent.items.value.single.canRetry, isFalse);
      expect(q.items.value.single.plate, '34BBB222');
      q.cancelScheduled();
    });
  });

  group('Ölçüt 2: bekletme ve tıkanmama', () {
    test('423, 5xx, 408, 429 ve ağ hatası kaydı kuyrukta tutar', () async {
      for (final s in [423, 500, 502, 503, 408, 429, null]) {
        freshPhone();
        final q = _queue((_) async => _fail(s));
        await q.enqueue(entryOf('34AAA111'));
        await q.flush();
        expect(q.items.value, hasLength(1), reason: '$s');
        expect(q.unsent.items.value, isEmpty, reason: '$s');
        expect(q.hasScheduledFlush, isTrue, reason: '$s');
        q.cancelScheduled();
      }
    });

    test('hep 500 alan ilk kayıt arkaya geçer; arkasındakiler gider, kendisi kaybolmaz', () {
      fakeAsync((async) {
        final sent = <String>[];
        final q = _queue((query) async => query['plate'] == '34BAD000' ? _fail(500) : sent.add(query['plate']!));
        q.items.value = [entryOf('34BAD000', id: 'bad'), entryOf('34AAA111'), entryOf('34BBB222')];
        q.flush();
        async.elapse(const Duration(seconds: 15));
        expect(sent, ['34AAA111', '34BBB222']);
        expect(q.items.value.single.requestId, 'bad');
        expect(q.hasScheduledFlush, isTrue); // denenmeye devam ediyor
        // ve yeni girişi bekletmez
        expect(q.hasEntriesAhead, isFalse);
        q.cancelScheduled();
      });
    });

    test('tur sürerken eklenen kayıt da aynı turda gider', () async {
      final gate = Completer<void>();
      final sent = <String>[];
      final q = _queue((query) async {
        if (sent.isEmpty) await gate.future;
        sent.add(query['plate']!);
      });
      await q.enqueue(entryOf('34AAA111'));
      final f = q.flush();
      await q.enqueue(entryOf('34BBB222'));
      gate.complete();
      await f;
      expect(sent, ['34AAA111', '34BBB222']);
    });
  });

  group('24 saati geçen kayıt', () {
    test('sessizce gönderilmez, arkasındakini tıkamaz; görevli onaylayınca gider', () async {
      final now = DateTime.utc(2026, 12, 24, 12);
      final sent = <String>[];
      final q = _queue((query) async => sent.add(query['checkInRequestId']!), now: () => now);
      await q.enqueue(entryOf('34OLD001', id: 'eski', at: now.subtract(const Duration(hours: 25))));
      await q.enqueue(entryOf('34NEW001', id: 'yeni', at: now.subtract(const Duration(hours: 23))));
      await q.flush();
      expect(sent, ['yeni']);
      expect(q.needsDecision(q.items.value.single), isTrue);
      expect(q.hasScheduledFlush, isFalse); // boşuna denenmiyor

      q.confirmOld('eski');
      await q.flush();
      expect(sent, ['yeni', 'eski']);
      expect(q.items.value, isEmpty);
    });
  });

  group('bekleyen girişi silme', () {
    test('silinen kaydın izi diskte kalır; iz yazılamazsa silinmez', () async {
      AppConstants.currentUser = 'ayse';
      final q = _queue((_) async => _fail(null));
      await q.enqueue(entryOf('34AAA111', id: 'r1'));
      DurableList.writeOverride = (key, _) async => key != LocalTraceLog.prefsKey;
      expect(await q.discard('r1'), DiscardResult.writeFailed);
      expect(q.items.value, hasLength(1));

      DurableList.writeOverride = null;
      expect(await q.discard('r1'), DiscardResult.done);
      killProcess();
      final q2 = _queue((_) async => null);
      await q2.load();
      expect(q2.items.value, isEmpty);
      final t = LocalTraceLog();
      await t.load();
      expect(t.items.value.single.plate, '34AAA111');
      expect(t.items.value.single.username, 'ayse');
    });

    test('o an gönderilen kayıt silinemez', () async {
      final gate = Completer<void>();
      final q = _queue((_) => gate.future);
      await q.enqueue(entryOf('34AAA111', id: 'r1'));
      final f = q.flush();
      await Future<void>.delayed(Duration.zero);
      expect(await q.discard('r1'), DiscardResult.sending);
      gate.complete();
      await f;
    });
  });

  group('doğrudan (çevrimiçi) giriş', () {
    test('istek yoldayken süreç ölürse kayıt kuyrukta aynı kimlikle geri gelir', () async {
      final q = _queue((_) => Completer<void>().future); // yanıt hiç gelmez
      unawaited(q.submit(entryOf('34AAA111', id: 'r1')));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(q.items.value, isEmpty); // ekranda "beklemede" görünmez

      killProcess();
      final q2 = _queue((_) async => null);
      await q2.load();
      expect(q2.items.value.single.requestId, 'r1');
    });

    test('başarıda diskte iz kalmaz ve istemci saati gönderilmez (sunucu saati geçerli)', () async {
      final sent = <Map<String, String>>[];
      final q = _queue((query) async => sent.add(query));
      expect((await q.submit(entryOf('34AAA111'))).kind, DirectKind.sent);
      expect(sent.single.containsKey('clientEntryTime'), isFalse);
      expect(await onDisk(EntryQueue.prefsKey), '[]');
    });

    test('500, 423, 401 ve ağ hatasında aynı kimlikle kuyruğa geçer', () async {
      for (final s in [500, 423, 401, null]) {
        freshPhone();
        final q = _queue((_) async => _fail(s));
        expect((await q.submit(entryOf('34AAA111', id: 'r1'))).kind, DirectKind.queued, reason: '$s');
        q.cancelScheduled();
        killProcess();
        final q2 = _queue((_) async => null);
        await q2.load();
        expect(q2.items.value.single.requestId, 'r1', reason: '$s');
      }
    });

    test('kesin ret listeye yazılır; "zaten içeride" yazılmaz (kaybolan bir şey yok)', () async {
      final q = _queue((query) async => _fail(query['plate'] == '34AAA111' ? 403 : 409, query['plate'] == '34AAA111' ? null : 'ALREADY_PARKED'));
      expect((await q.submit(entryOf('34AAA111'))).kind, DirectKind.rejected);
      expect((await q.submit(entryOf('34BBB222'))).kind, DirectKind.rejected);
      expect(q.unsent.items.value.map((u) => u.entry.plate), ['34AAA111']);
      expect(q.contains('34BBB222'), isFalse);
    });
  });

  group('disk', () {
    test('yazma hatası yutulmaz: stored=false; sonra yeniden yazılınca kayıt süreç ölümünü atlatır', () async {
      final q = _queue((_) async => _fail(null));
      DurableList.writeOverride = (_, _) async => throw StateError('disk dolu');
      await q.enqueue(entryOf('34AAA111', id: 'r1'));
      expect(q.stored, isFalse);
      expect(DurableList.writeFailed.value, isTrue);

      DurableList.writeOverride = null;
      await DurableList.retryFailed();
      expect(DurableList.writeFailed.value, isFalse);
      killProcess();
      final q2 = _queue((_) async => null);
      await q2.load();
      expect(q2.items.value.single.requestId, 'r1');
    });

    test('bozuk kayıt sessizce atılmaz: ham metin yedeklenir, sağlam kayıtlar okunur', () async {
      final good = entryOf('34AAA111', id: 'iyi').toJson();
      final raw = jsonEncode([good, {'plate': 'eksik'}]);
      freshPhone({EntryQueue.prefsKey: raw});
      final q = _queue((_) async => null);
      await q.load();
      expect(q.items.value.single.requestId, 'iyi');
      expect(await onDisk('${EntryQueue.prefsKey}_bozuk'), raw);

      freshPhone({EntryQueue.prefsKey: '[{yarım'});
      final q2 = _queue((_) async => null);
      await q2.enqueue(entryOf('34BBB222'));
      expect(await onDisk('${EntryQueue.prefsKey}_bozuk'), '[{yarım');
    });

    test('diskteki kuyruk okunmadan eklenen giriş eski kayıtların üstüne yazmaz', () async {
      await _queue((_) async => null).enqueue(entryOf('34AAA111', id: 'r1'));
      killProcess();
      final q = _queue((_) async => null);
      await q.enqueue(entryOf('34BBB222', id: 'r2')); // load() çağrılmadı
      killProcess();
      final q2 = _queue((_) async => null);
      await q2.load();
      expect(q2.items.value.map((e) => e.requestId), ['r1', 'r2']);
    });

    test('Ölçüt 6: pending_check_ins_v1 biçimi 1.0.1+10 ile aynı (alan adları ve dizi)', () async {
      final q = _queue((_) async => null);
      final at = DateTime.utc(2026, 12, 24, 8, 15);
      await q.enqueue(PendingEntry(
          requestId: 'rid', plate: 'M AB 1234', street: 'S', type: 'LARGE', side: 'RIGHT', zoneId: 3, username: 'u',
          foreign: true, foreignCountryCode: 'd', createdAt: at));
      expect(EntryQueue.prefsKey, 'pending_check_ins_v1');
      expect(jsonDecode((await onDisk('pending_check_ins_v1'))!), [
        {
          'requestId': 'rid', 'plate': 'MAB1234', 'street': 'S', 'type': 'LARGE', 'side': 'RIGHT', 'zoneId': 3,
          'username': 'u', 'foreignPlate': true, 'foreignCountryCode': 'D', 'createdAt': '2026-12-24T08:15:00.000Z',
        }
      ]);
    });
  });

  test('stop(): oturum kapanınca hiçbir şey gönderilmez, kayıt diskte kalır; load() yeniden açar', () async {
    var sends = 0;
    final q = _queue((_) async => sends++);
    await q.enqueue(entryOf('34AAA111'));
    q.stop();
    await q.flush();
    q.flushLater(maxJitter: Duration.zero);
    expect(q.hasScheduledFlush, isFalse);
    expect(sends, 0);
    await q.load();
    await q.flush();
    expect(sends, 1);
  });
}

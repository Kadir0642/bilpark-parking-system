// Ortak telefonda kayıt sahipliği: başka görevlinin bekleyen girişi, ödemesi ve reddedilen girişi bu oturumla
// gönderilmez, sorgulanmaz, silinmez ve bu görevlinin işini engellemez.
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/entry_queue.dart';
import 'package:bilpark/core/exit_journal.dart';
import 'package:bilpark/core/unsent_entries.dart';
import 'durability_support.dart';

ExitIntent _pay(String user, {ExitState state = ExitState.notSaved}) => ExitIntent(
    kind: ExitKind.checkOut, plate: '34ABC123', method: 'CASH', amount: 50, spotId: 7, //
    entryTime: '2026-12-24T09:00:00', username: user, state: state, retryable: true);

void main() {
  setUp(() {
    freshPhone();
    AppConstants.currentUser = 'mehmet';
  });

  test('ödeme günlüğü: Ayşe\'nin kaydı için sunucuya hiçbir istek gitmez, kayıt değişmez ve silinemez', () async {
    final calls = <String>[];
    final j = ExitJournal(
        post: (p, _) async => calls.add('POST $p'),
        get: (p, _) async {
          calls.add('GET $p');
          throw const ApiException(403, 'FORBIDDEN', 'başka saha'); // Mehmet bu aracı göremez
        });
    for (final state in [ExitState.unknown, ExitState.notSaved]) {
      final a = _pay('ayse', state: state);
      j.items.value = [a];
      await j.checkOpen();
      await j.check(a.id);
      await j.retry(a.id, confirmAmount: (_) async => true);
      j.onVehicleEvent('34ABC123');
      expect(await j.dismiss(a.id), isFalse);
      expect(j.items.value.single, same(a));
    }
    expect(calls, isEmpty);
    j.stop();
  });

  test('Ayşe\'nin açık kaydı Mehmet\'in aynı araca işlem yapmasını engellemez ve silinmez', () async {
    final j = ExitJournal(post: (_, _) async => {'fee': 50}, get: (_, _) async => null);
    final a = _pay('ayse', state: ExitState.unknown);
    j.items.value = [a];
    expect(j.openFor('34ABC123', a.entryTime), isNull);
    final m = _pay('mehmet', state: ExitState.waiting);
    expect(await j.begin(m), isTrue);
    await j.sendNow(m.id);
    expect(j.items.value, [same(a)]);
    AppConstants.currentUser = 'ayse';
    expect(j.openFor('34ABC123', a.entryTime), same(a));
    j.stop();
  });

  test('giriş kuyruğu: Ayşe\'nin bekleyen girişi aynı plakayı engellemez; gönderilmez, silinemez', () async {
    final sent = <String>[];
    final q = EntryQueue(send: (query) async => sent.add(query['checkInRequestId']!), pacing: Duration.zero);
    await q.enqueue(entryOf('34ABC123', id: 'a', user: 'ayse'));
    expect((await q.submit(entryOf('34ABC123', id: 'm', user: 'mehmet'))).kind, DirectKind.sent);
    await q.flush();
    expect(await q.discard('a'), isNot(DiscardResult.done));
    expect(sent, ['m']);
    expect(q.items.value.single.requestId, 'a');
    AppConstants.currentUser = 'ayse';
    await q.flush();
    expect(sent, ['m', 'a']);
    q.stop();
  });

  test('gönderilemeyen giriş başkasının adına yeniden gönderilmez ve kaldırılamaz', () async {
    final sent = <String>[];
    final q = EntryQueue(send: (query) async => sent.add(query['plate']!));
    final u = UnsentEntry(entry: entryOf('34ABC123', user: 'ayse'), statusCode: 403, message: 'x');
    await q.unsent.add(u);
    expect(await q.requeue(u), isFalse);
    expect(await q.unsent.dismiss(u), isFalse);
    expect(q.unsent.items.value, [u]);
    expect(sent, isEmpty);
    AppConstants.currentUser = 'ayse';
    expect(await q.requeue(u), isTrue);
    await q.flush();
    expect(sent, ['34ABC123']);
    q.stop();
  });
}

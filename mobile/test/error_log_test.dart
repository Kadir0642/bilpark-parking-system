import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/error_log.dart';
import 'durability_support.dart';

void main() {
  setUp(freshPhone);

  test('plaka, token ve istek içeriği yazılmaz; tür ve koddaki yer yazılır', () async {
    final log = ErrorLog();
    final stack = StackTrace.fromString('#0      _X.y (package:bilpark/core/x.dart:10:5)\n#1      z (dart:async)');
    await log.record(StateError('34ABC123 Bearer test-secret-token'), stack);
    await log.record(const FormatException('kötü', '{"plate":"34ABC123"}'), stack);
    await log.record(const ApiException(409, 'ALREADY_PARKED', '34ABC123 zaten içeride'), stack);
    final disk = (await onDisk(ErrorLog.prefsKey))!;
    expect(disk, isNot(contains('34ABC123')));
    expect(disk, isNot(contains('secret')));
    expect(log.items.value.first.what, 'ApiException 409 ALREADY_PARKED');
    expect(log.items.value.first.where, contains('core/x.dart:10:5'));
    expect(log.items.value.first.where, isNot(contains('dart:async')));
  });

  test('son 20 hata tutulur, yeniden başlatmada durur; art arda aynı hata tek satırdır', () async {
    final log = ErrorLog();
    for (var i = 0; i < 30; i++) {
      await log.record(RangeError.range(i, 0, 1), StackTrace.fromString('#0 a (package:bilpark/a.dart:$i:1)'));
    }
    await log.record(RangeError.range(29, 0, 1), StackTrace.fromString('#0 a (package:bilpark/a.dart:29:1)'));
    expect(log.items.value, hasLength(ErrorLog.maxItems));
    killProcess();
    final again = ErrorLog();
    await again.load();
    expect(again.items.value, hasLength(20));
    expect(again.items.value.first.where, contains('a.dart:29'));
    expect(jsonDecode((await onDisk(ErrorLog.prefsKey))!), hasLength(20));
  });
}

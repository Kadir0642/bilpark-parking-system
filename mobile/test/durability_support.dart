// Dayanıklılık testlerinin ortak parçaları.
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilpark/core/api_client.dart';
import 'package:bilpark/core/constants.dart';
import 'package:bilpark/core/durable_store.dart';
import 'package:bilpark/core/entry_queue.dart';

/// Süreç ölümü: bellekteki her şey gider, diske GERÇEKTEN yazılmış olan kalır. Test bundan sonra yeni
/// EntryQueue / ExitJournal / UnsentEntries örnekleri kurar.
void killProcess() => SharedPreferences.resetStatic();

void freshPhone([Map<String, Object> disk = const {}]) {
  SharedPreferences.setMockInitialValues(disk);
  SharedPreferences.resetStatic();
  DurableList.resetForTest();
  ApiClient.resetCache();
  AppConstants.clearAuth();
}

Future<String?> onDisk(String key) async => (await SharedPreferences.getInstance()).getString(key);

PendingEntry entryOf(String plate, {String? id, String? user, DateTime? at, String street = 'TEVFIK_BEY'}) => PendingEntry(
    requestId: id ?? newRequestId(), plate: plate, street: street, type: 'SMALL', side: 'LEFT', username: user, createdAt: at);

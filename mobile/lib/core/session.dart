// Oturumun kapanma sırası tek yerde: ÖNCE görevlinin onayladığı işlemler gönderilip sonucu beklenir, SONRA vardiya
// sunucuda kapatılır, EN SON token silinir. Token önce silinirse yoldaki ödeme yetkisiz kalır ve kaybolur.

import 'dart:async';
import 'package:shared_preferences/shared_preferences.dart';
import 'api_client.dart';
import 'constants.dart';
import 'entry_queue.dart';
import 'exit_journal.dart';
import 'live_sync.dart';

/// Sunucuya ulaşmamış ya da sonucu kesinleşmemiş işlemler (yalnızca bu kullanıcınınkiler).
class PendingWork {
  final List<PendingEntry> entries;
  final List<ExitIntent> exits;
  const PendingWork(this.entries, this.exits);

  factory PendingWork.current() {
    final user = AppConstants.currentUser;
    return PendingWork(
        entryQueue.mine,
        exitJournal.items.value
            .where((i) => i.state != ExitState.closedElsewhere && (user == null || i.username == null || i.username == user))
            .toList());
  }

  bool get isEmpty => entries.isEmpty && exits.isEmpty;
  int get length => entries.length + exits.length;
}

/// Bekleyen işlemleri gönderir ve sonucunu en çok [limit] kadar bekler; geriye kalanları döndürür.
Future<PendingWork> settlePendingWork({Duration limit = const Duration(seconds: 20)}) async {
  await Future.wait([exitJournal.settle(limit), entryQueue.settle(limit)]);
  return PendingWork.current();
}

/// Oturumu kapatır. [notifyServer]: vardiya sunucuda da kapatılır; hatası döner (yerel çıkış yine yapılır).
Future<ApiException?> closeSession({bool notifyServer = true}) async {
  ApiException? error;
  // Otomatik gönderimler durur; yoksa zamanlayıcılar çıkıştan sonra yetkisiz istek atar. Kayıtlar diskte kalır.
  entryQueue.stop();
  exitJournal.stop();
  if (notifyServer) {
    try {
      if (await ApiClient.getToken() != null) await ApiClient.post('/auth/logout');
    } on ApiException catch (e) {
      error = e;
    }
  }
  await liveSync.stop();
  await ApiClient.clearToken();
  AppConstants.clearAuth();
  final prefs = await SharedPreferences.getInstance();
  await prefs.remove('user_role');
  await prefs.remove('username');
  return error;
}

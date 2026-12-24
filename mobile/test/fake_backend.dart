// Sahte sunucu: araç listesi, canlı akış (SSE), olay günlüğü ve özet. İstekler [requests] içinde sayılır.
// [modern] false iken bugünkü canlı sunucu gibi davranır: X-Sync-Version, spot, spotId ve /me/summary yoktur.
import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class FakeBackend {
  bool modern;
  bool online = true;

  /// Liste isteği bu hatayla yanıtlanır.
  int? filterStatus;

  /// Doluysa liste yanıtı (istek anındaki hâliyle) bekletilir.
  Completer<void>? filterHold;

  /// Doluysa /me bu durumla yanıtlanır (401, 503).
  int? meStatus;
  Map<String, dynamic> me = {'id': 2, 'username': 'ayse.k', 'role': 'OFFICER', 'zoneId': 1, 'zoneName': 'Bölüm 1'};

  final List<String> requests = []; // "GET /parking/filter"
  final List<http.BaseRequest> raw = [];
  final Map<int, Map<String, dynamic>> inside = {};
  final List<Map<String, dynamic>> records = [];
  final List<Map<String, dynamic>> log = [];
  final List<StreamController<List<int>>> _streams = [];
  int version = 100;
  int _nextId = 1;

  FakeBackend({this.modern = true});

  int count(String path) => requests.where((r) => r == path).length;
  bool get streaming => _streams.isNotEmpty;

  Map<String, dynamic> _publish(String type, Map<String, dynamic> payload, {String scope = 'ZONE'}) {
    final e = {
      'version': ++version, 'type': type, 'scope': scope, 'zoneId': scope == 'ZONE' ? 1 : null, //
      'street': 'TEVFIK_BEY', 'at': DateTime.now().toIso8601String(), 'payload': payload,
    };
    log.add(e);
    for (final s in _streams) {
      s.add(_frame(type, e));
    }
    return e;
  }

  static List<int> _frame(String name, Object data) => utf8.encode('event:$name\ndata:${jsonEncode(data)}\n\n');

  /// Araç girer; satırı döner. Olay yayınlanır.
  Map<String, dynamic> enter(String plate, {String side = 'LEFT', DateTime? at, bool sub = false, double debt = 0}) {
    final id = _nextId++;
    final row = {
      'id': id, 'currentPlate': plate, 'side': side, 'currentType': 'SMALL', 'street': 'TEVFIK_BEY', //
      'entryTime': (at ?? DateTime.now()).toIso8601String(), 'zone': {'id': 1, 'zoneName': 'Bölüm 1'},
      'accumulatedDebt': debt, 'hasSubscription': sub, 'foreignPlate': false,
    };
    inside[id] = row;
    _publish('VEHICLE_ENTERED', {
      'plate': plate, 'vehicleType': 'SMALL', 'zoneId': 1, 'street': 'TEVFIK_BEY', 'side': side, 'spotId': id, //
      'entryTime': row['entryTime'], 'hasSubscription': sub, if (modern) 'spot': row,
    });
    return row;
  }

  Map<String, dynamic> leave(String plate, {String by = 'mehmet.t', String type = 'EXITED', String method = 'CASH', double fee = 50}) {
    final row = inside.values.firstWhere((r) => r['currentPlate'] == plate);
    inside.remove(row['id']);
    final rec = {
      'id': 9000 + (row['id'] as int), 'licensePlate': plate, 'status': type == 'EXITED' ? 'PAID' : type, 'fee': fee, //
      'paymentMethod': method, 'entryTime': row['entryTime'], 'exitTime': DateTime.now().toIso8601String(),
      'zone': {'id': 1}, 'collectedByUsername': by,
    };
    records.insert(0, rec);
    _publish('VEHICLE_$type', {
      'plate': plate, 'recordId': rec['id'], 'zoneId': 1, 'street': 'TEVFIK_BEY', 'fee': fee, if (modern) 'spotId': row['id'], //
    });
    return rec;
  }

  void deactivate(String user) => _publish('USER_DEACTIVATED', {'userId': 2, 'username': user}, scope: 'USER');

  int _seconds = 0;

  /// Bir saniye geçti: 25 sn'de bir yaşam sinyali.
  void second() {
    if (++_seconds % 25 == 0) heartbeat();
  }

  void heartbeat() {
    for (final s in _streams) {
      s.add(_frame('HEARTBEAT', {'version': version}));
    }
  }

  /// Kaçan olaylar oynatılamıyor.
  void reset() {
    for (final s in _streams) {
      s.add(_frame('RESET', {'version': version}));
    }
  }

  /// Akış kopar (sunucu kapattı); istemci kendisi yeniden bağlanır.
  void dropStreams() {
    final open = List.of(_streams);
    _streams.clear();
    for (final s in open) {
      unawaited(s.close());
    }
  }

  http.Client client() => MockClient.streaming((req, body) async {
        raw.add(req);
        final path = req.url.path.replaceFirst('/api', '');
        requests.add('${req.method} $path');
        final q = req.url.queryParameters;
        if (!online) throw http.ClientException('bağlantı yok');
        http.StreamedResponse send(Object? json, {int status = 200, Map<String, String> headers = const {}}) =>
            http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(json))), status,
                headers: {'content-type': 'application/json; charset=utf-8', ...headers});
        http.StreamedResponse missing() => send({'error': 'Kayıt bulunamadı.', 'code': 'NOT_FOUND'}, status: 404);
        final user = me['username'] as String;
        switch (path) {
          case '/sync':
            final since = int.tryParse(q['since'] ?? '');
            return send({
              'version': version,
              'events': since == null ? [] : log.where((e) => (e['version'] as int) > since).toList(),
              'hasMore': false,
              'resetRequired': false,
            });
          case '/events':
            late final StreamController<List<int>> c;
            c = StreamController<List<int>>(onCancel: () async => _streams.remove(c));
            _streams.add(c);
            c.add(_frame('HELLO', {'version': version}));
            final since = int.parse(q['since']!);
            for (final e in log) {
              if ((e['version'] as int) > since) c.add(_frame(e['type'] as String, e));
            }
            return http.StreamedResponse(c.stream, 200);
          case '/parking/filter':
            if (filterStatus != null) return send({'error': 'x'}, status: filterStatus!);
            final list = send(inside.values.toList(), headers: {if (modern) 'x-sync-version': '$version'});
            await filterHold?.future;
            return list;
          case '/parking/check-in':
            return send(enter(q['plate']!, side: q['side']!));
          case '/parking/check-out':
            return send(leave(q['plate']!, by: user, method: q['paymentMethod']!));
          case '/parking/runaway':
            return send(leave(q['plate']!, by: user, type: 'RUNAWAY'));
          case '/parking/fee-preview':
            final row = inside.values.where((r) => r['currentPlate'] == q['plate']).firstOrNull;
            return row == null
                ? missing()
                : send({'plate': q['plate'], 'entryTime': row['entryTime'], 'fee': 50, 'hasSubscription': false, 'segments': []});
          case '/parking/history':
            final all = modern && q['status'] != null ? records.where((r) => r['status'] == q['status']) : records;
            return send(all.take(modern && q['status'] != null ? 200 : 50).toList());
          case '/me/summary':
            if (!modern) return missing();
            final mine = records.where((r) => r['collectedByUsername'] == user).toList();
            double sum(bool Function(Map) f) => mine.where(f).fold(0.0, (a, r) => a + (r['fee'] as double));
            bool paid(Map r) => r['status'] == 'PAID';
            return send({
              'username': user,
              'cash': sum((r) => paid(r) && r['paymentMethod'] == 'CASH'),
              'pos': sum((r) => paid(r) && r['paymentMethod'] == 'POS'),
              'collected': sum(paid),
              'paidCount': mine.where(paid).length,
              'subscriptionExits': 0,
              'runawayCount': mine.where((r) => r['status'] == 'RUNAWAY').length,
              'runawayAmount': 0.0,
            });
          case '/me':
            return meStatus == null ? send(me) : send({'error': 'x', 'code': 'UNAUTHORIZED'}, status: meStatus!);
          case '/vehicle-types' || '/streets':
            return send([]);
          case '/license/status':
            return send({'state': 'ACTIVE'});
        }
        return send({});
      });
}

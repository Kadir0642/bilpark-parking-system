// Kalıcı HTTP istemcisi, gerçek yerel soketlerle: bağlantı yeniden kullanılır, yazma asla tekrarlanmaz,
// bayat bağlantıda okuma bir kez yenilenir, havuz yenilenince süren istek ölmez.
import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilpark/core/api_client.dart';
import 'durability_support.dart';

/// Ham soket sunucusu: bağlantı ve istek sayar; istenirse isteği alıp yanıt vermeden bağlantıyı koparır.
class _RawServer {
  late final ServerSocket _s;
  final sockets = <Socket>[];
  int connections = 0;
  final requests = <String>[];

  /// Yanıt gövdesi; null: bağlantı yanıt verilmeden kapatılır.
  Future<String?> Function(int connection, String requestLine) answer = (_, _) async => '{}';

  Future<void> start() async {
    _s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _s.listen((socket) {
      final no = ++connections;
      sockets.add(socket);
      var buf = '';
      socket.listen((data) async {
        buf += String.fromCharCodes(data);
        while (buf.contains('\r\n\r\n')) {
          final line = buf.split('\r\n').first;
          buf = buf.substring(buf.indexOf('\r\n\r\n') + 4);
          requests.add(line);
          final body = await answer(no, line);
          if (body == null) {
            socket.destroy();
            return;
          }
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nContent-Type: application/json\r\n\r\n$body');
        }
      }, onError: (_) {}, onDone: () {});
      socket.done.catchError((_) {});
    });
  }

  Future<void> stop() async {
    for (final s in sockets) {
      s.destroy();
    }
    await _s.close();
  }

  /// Uygulamanın https adresine açacağı bağlantıları bu sunucuya yönlendirir.
  Future<void> run(Future<void> Function() body) => HttpOverrides.runWithHttpOverrides(body, _ToLocal(_s.port));
}

class _ToLocal extends HttpOverrides {
  final int port;
  _ToLocal(this.port);

  @override
  HttpClient createHttpClient(SecurityContext? context) => super.createHttpClient(context)
    ..connectionFactory = (_, _, _) => Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

void main() {
  late _RawServer server;
  setUp(() async {
    freshPhone();
    server = _RawServer();
    await server.start();
  });
  tearDown(() async {
    ApiClient.resetCache();
    await server.stop();
  });

  test('art arda 20 istek tek bağlantı açar', () => server.run(() async {
        for (var i = 0; i < 20; i++) {
          await ApiClient.get('/me');
        }
        expect(server.requests, hasLength(20));
        expect(server.connections, 1);
      }));

  test('bayat bağlantı: GET bir kez yeni bağlantıyla denenir ve başarır', () => server.run(() async {
        server.answer = (conn, line) async => conn == 1 && server.requests.length > 1 ? null : '{"ok":1}';
        await ApiClient.get('/me');
        expect(await ApiClient.get('/me'), {'ok': 1});
        expect(server.connections, 2);
      }));

  test('bayat bağlantı: POST ASLA tekrarlanmaz, sonuç belirsiz (statusCode null) döner', () => server.run(() async {
        server.answer = (_, line) async => line.startsWith('POST') ? null : '{}';
        await ApiClient.get('/me');
        await expectLater(ApiClient.post('/parking/check-out', query: {'plate': 'X'}),
            throwsA(isA<ApiException>().having((e) => e.statusCode, 'statusCode', isNull)));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(server.requests.where((r) => r.startsWith('POST')), hasLength(1));
      }));

  test('renewConnections süren isteği öldürmez; sonraki istek yeni bağlantı açar', () => server.run(() async {
        final gate = Completer<String?>();
        server.answer = (_, line) => line.contains('/yavas') ? gate.future : Future.value('{}');
        final slow = ApiClient.get('/yavas');
        while (server.requests.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        ApiClient.renewConnections();
        await ApiClient.get('/me');
        gate.complete('{"tamam":true}');
        expect(await slow, {'tamam': true});
        expect(server.connections, 2);
      }));
}

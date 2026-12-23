// GET /parking/filter tek yerden çağrılır.
// Açılışta ana sayfa ve cadde ekranı aynı karede kurulur ve aynı listeyi ister: aynı olay döngüsü adımında gelen
// aynı istekler tek ağ isteğini paylaşır. Daha sonra gelen çağrı PAYLAŞMAZ; süren istek, aradaki canlı olayı
// görmemiş olabilir.

import 'dart:async';
import 'api_client.dart';

({String street, bool background, Future<dynamic> result})? _justStarted;

Future<List<dynamic>> fetchSpotList(String street, {bool background = false}) async {
  final cur = _justStarted;
  final Future<dynamic> result;
  if (cur != null && cur.street == street && cur.background == background) {
    result = cur.result;
  } else {
    result = ApiClient.get('/parking/filter', query: {'street': street}, background: background);
    _justStarted = (street: street, background: background, result: result);
    scheduleMicrotask(() => _justStarted = null);
  }
  final data = await result;
  return data is List ? data : const [];
}

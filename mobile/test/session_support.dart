// Oturum testlerinin ortak yardımcıları.
import 'dart:convert';

/// Sunucunun verdiğiyle aynı biçimde (sub, exp) ama imzası sahte JWT.
String fakeToken(String user, {required DateTime exp}) {
  String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'HS256'})}.${part({'sub': user, 'role': 'ROLE_OFFICER', 'exp': exp.millisecondsSinceEpoch ~/ 1000})}.test-secret-imza';
}

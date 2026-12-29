import 'dart:convert';
import 'dart:io';

/// Shared HTTP JSON / SSE / Multipart helpers for the local offline Desktop Bridge Server.
class BridgeHttp {
  static Future<void> sendJson(HttpResponse res, Object? data, {int statusCode = 200}) async {
    res.statusCode = statusCode;
    res.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
    res.headers.set('Cache-Control', 'no-store');
    res.add(utf8.encode(jsonEncode(data)));
    await res.close();
  }

  static Future<void> sendError(HttpResponse res, int statusCode, Object? detail) async {
    await sendJson(res, {'detail': detail}, statusCode: statusCode);
  }

  static Future<Map<String, dynamic>> readJsonBody(HttpRequest req) async {
    final bytes = await readBodyBytes(req);
    if (bytes.isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return <String, dynamic>{};
  }

  static Future<List<int>> readBodyBytes(HttpRequest req) async {
    final chunks = <int>[];
    await for (final chunk in req) {
      chunks.addAll(chunk);
    }
    return chunks;
  }

  static void prepareSse(HttpResponse res) {
    res.statusCode = 200;
    res.headers.set('Content-Type', 'text/event-stream; charset=utf-8');
    res.headers.set('Cache-Control', 'no-cache');
    res.headers.set('Connection', 'keep-alive');
    res.bufferOutput = false;
  }

  static Future<void> sendSseEvent(HttpResponse res, Map<String, dynamic> payload) async {
    res.add(utf8.encode('data: ${jsonEncode(payload)}\n\n'));
    await res.flush();
  }

  /// Simple RFC-2046 multipart/form-data parser for offline file uploads (TXT/MD/JSON/.json.gz).
  static Future<({Map<String, String> fields, String? fileName, List<int>? fileBytes})> readMultipart(
    HttpRequest req,
  ) async {
    final ct = req.headers.contentType;
    final boundary = ct?.parameters['boundary'];
    final rawBytes = await readBodyBytes(req);
    if (boundary == null || boundary.isEmpty) {
      return (fields: <String, String>{}, fileName: null, fileBytes: rawBytes);
    }

    final fields = <String, String>{};
    String? fileName;
    List<int>? fileBytes;

    final rawLatin = latin1.decode(rawBytes);
    final sep = '--$boundary';
    final parts = rawLatin.split(sep);
    for (final part in parts) {
      if (part.isEmpty || part.startsWith('--')) continue;
      final trimmed = part.startsWith('\r\n') ? part.substring(2) : part;
      final headerEnd = trimmed.indexOf('\r\n\r\n');
      if (headerEnd < 0) continue;
      final headerStr = trimmed.substring(0, headerEnd);
      var bodyStr = trimmed.substring(headerEnd + 4);
      if (bodyStr.endsWith('\r\n')) {
        bodyStr = bodyStr.substring(0, bodyStr.length - 2);
      }

      final nameMatch = RegExp(r'name="([^"]+)"').firstMatch(headerStr);
      final fnameMatch = RegExp(r'filename="([^"]*)"').firstMatch(headerStr);
      final fieldName = nameMatch?.group(1) ?? '';
      if (fnameMatch != null) {
        final rawFn = fnameMatch.group(1) ?? 'upload.txt';
        try {
          fileName = utf8.decode(latin1.encode(rawFn), allowMalformed: true);
        } catch (_) {
          fileName = rawFn;
        }
        fileBytes = latin1.encode(bodyStr);
      } else if (fieldName.isNotEmpty) {
        try {
          fields[fieldName] = utf8.decode(latin1.encode(bodyStr), allowMalformed: true);
        } catch (_) {
          fields[fieldName] = bodyStr;
        }
      }
    }
    return (fields: fields, fileName: fileName, fileBytes: fileBytes);
  }

  static Map<String, dynamic> extractJsonObject(String raw) {
    final m = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
    if (m == null) return <String, dynamic>{};
    try {
      final dec = jsonDecode(m.group(0)!);
      if (dec is Map) return Map<String, dynamic>.from(dec);
    } catch (_) {}
    return <String, dynamic>{};
  }

  static List<dynamic> extractJsonArray(String raw) {
    final m = RegExp(r'\[[\s\S]*\]').firstMatch(raw);
    if (m == null) return <dynamic>[];
    try {
      final dec = jsonDecode(m.group(0)!);
      if (dec is List) return dec;
    } catch (_) {}
    return <dynamic>[];
  }
}

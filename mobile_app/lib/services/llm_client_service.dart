import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models/app_models.dart';

class LlmEndpointConfig {
  final String baseUrl;
  final String apiKey;
  final String model;
  LlmEndpointConfig({required this.baseUrl, required this.apiKey, required this.model});
}

/// Streaming state machine that strips `<think>...</think>` blocks cleanly across arbitrary chunk boundaries.
class ThinkTagStreamFilter {
  static const String _openTag = '<think>';
  static const String _closeTag = '</think>';

  bool _inThink = false;
  String _buf = '';
  bool _emittedAny = false;

  String feed(String chunk) {
    if (chunk.isEmpty) return '';
    _buf += chunk;
    final out = StringBuffer();

    while (_buf.isNotEmpty) {
      final low = _buf.toLowerCase();
      if (!_inThink) {
        final idx = low.indexOf(_openTag);
        if (idx != -1) {
          if (idx > 0) {
            out.write(_buf.substring(0, idx));
            _emittedAny = true;
          }
          _buf = _buf.substring(idx + _openTag.length);
          _inThink = true;
          continue;
        }
        int hold = 0;
        final maxCheck = _buf.length < (_openTag.length - 1) ? _buf.length : (_openTag.length - 1);
        for (int k = maxCheck; k > 0; k--) {
          if (_openTag.startsWith(low.substring(low.length - k))) {
            hold = k;
            break;
          }
        }
        final emitLen = _buf.length - hold;
        if (emitLen > 0) {
          out.write(_buf.substring(0, emitLen));
          _emittedAny = true;
          _buf = _buf.substring(emitLen);
        }
        break;
      } else {
        final idx = low.indexOf(_closeTag);
        if (idx != -1) {
          _buf = _buf.substring(idx + _closeTag.length);
          if (!_emittedAny) {
            _buf = _buf.replaceFirst(RegExp(r'^[\r\n]+'), '');
          }
          _inThink = false;
          continue;
        }
        const keep = _closeTag.length - 1;
        if (_buf.length > keep) {
          _buf = _buf.substring(_buf.length - keep);
        }
        break;
      }
    }
    return out.toString();
  }

  String flush() {
    if (_inThink) {
      _buf = '';
      return '';
    }
    final rem = _buf;
    _buf = '';
    return rem;
  }

  static String stripAll(String raw) {
    if (raw.isEmpty) return '';
    final cleaned = raw.replaceAll(RegExp(r'<think>[\s\S]*?(?:</think>|$)', caseSensitive: false), '').trim();
    return cleaned.isNotEmpty ? cleaned : raw.trim();
  }
}

class LlmClientService {
  LlmClientService._();
  static final LlmClientService instance = LlmClientService._();

  final http.Client _sharedClient = http.Client();

  bool _isRetryableStatus(int code) => code == 429 || code == 502 || code == 503 || code == 504;

  bool _isReasoningModel(String model) {
    final low = model.trim().toLowerCase();
    if (low.isEmpty) return false;
    if (low.contains('reasoner') ||
        low.contains('qwq') ||
        low.contains('-thinking') ||
        low.contains('_thinking') ||
        low.contains(':thinking') ||
        low.contains('-r1') ||
        low.contains('/r1')) {
      return true;
    }
    return low.startsWith('o1') || low.startsWith('o3') || low.startsWith('o4-');
  }

  LlmEndpointConfig resolveTier(AppSettings s, String tier) {
    if (tier == 'architect') {
      return LlmEndpointConfig(
        baseUrl: s.architectBaseUrl.trim().isNotEmpty ? s.architectBaseUrl.trim() : s.llmBaseUrl.trim(),
        apiKey: s.architectApiKey.trim().isNotEmpty ? s.architectApiKey.trim() : s.llmApiKey.trim(),
        model: s.architectModel.trim().isNotEmpty ? s.architectModel.trim() : s.llmModel.trim(),
      );
    }
    if (tier == 'fast') {
      return LlmEndpointConfig(
        baseUrl: s.fastBaseUrl.trim().isNotEmpty ? s.fastBaseUrl.trim() : s.llmBaseUrl.trim(),
        apiKey: s.fastApiKey.trim().isNotEmpty ? s.fastApiKey.trim() : s.llmApiKey.trim(),
        model: s.fastModel.trim().isNotEmpty ? s.fastModel.trim() : s.llmModel.trim(),
      );
    }
    return LlmEndpointConfig(
      baseUrl: s.llmBaseUrl.trim(),
      apiKey: s.llmApiKey.trim(),
      model: s.llmModel.trim(),
    );
  }

  Uri _chatUri(String baseUrl) {
    final clean = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    return Uri.parse('$clean/chat/completions');
  }

  Future<String> chatCompletion(
    AppSettings settings,
    List<Map<String, String>> messages, {
    String tier = 'writer',
    double temperature = 0.7,
    int? maxTokens,
    double? frequencyPenalty,
    double? presencePenalty,
    bool stripThink = true,
  }) async {
    final cfg = resolveTier(settings, tier);
    if (cfg.baseUrl.isEmpty || cfg.apiKey.isEmpty || cfg.model.isEmpty) {
      throw Exception('请先在「模型与存储设置」中配置外接模型 Base URL、API Key 与模型名称');
    }
    final uri = _chatUri(cfg.baseUrl);
    final headers = {
      'Content-Type': 'application/json',
      'Authorization': 'Bearer ${cfg.apiKey}',
    };
    final int? effMax = maxTokens == null
        ? null
        : (_isReasoningModel(cfg.model) ? (maxTokens * 2 < 2400 ? 2400 : maxTokens * 2) : maxTokens);
    final payloadMap = <String, dynamic>{
      'model': cfg.model,
      'messages': messages,
      'temperature': temperature,
      'stream': false,
      if (effMax != null) 'max_tokens': effMax,
      if (frequencyPenalty != null) 'frequency_penalty': frequencyPenalty,
      if (presencePenalty != null) 'presence_penalty': presencePenalty,
    };

    http.Response? res;
    Object? lastErr;
    for (int attempt = 0; attempt < 4; attempt++) {
      try {
        res = await _sharedClient
            .post(uri, headers: headers, body: jsonEncode(payloadMap))
            .timeout(const Duration(seconds: 90));
        if (res.statusCode >= 200 && res.statusCode < 300) {
          break;
        }
        final errLow = res.body.toLowerCase();
        if ((payloadMap.containsKey('frequency_penalty') || payloadMap.containsKey('presence_penalty')) &&
            (res.statusCode == 400 || errLow.contains('penalty') || errLow.contains('unsupported'))) {
          payloadMap.remove('frequency_penalty');
          payloadMap.remove('presence_penalty');
          continue;
        }
        if (_isRetryableStatus(res.statusCode) && attempt < 3) {
          await Future.delayed(Duration(milliseconds: 1200 * (attempt + 1)));
          continue;
        }
        throw Exception('模型请求失败 (${res.statusCode}): ${res.body}');
      } on TimeoutException catch (e) {
        lastErr = e;
        if (attempt < 3) {
          await Future.delayed(Duration(milliseconds: 1200 * (attempt + 1)));
          continue;
        }
        rethrow;
      } catch (e) {
        lastErr = e;
        if (attempt < 3 && (e.toString().contains('429') || e.toString().contains('SocketException'))) {
          await Future.delayed(Duration(milliseconds: 1200 * (attempt + 1)));
          continue;
        }
        rethrow;
      }
    }
    if (res == null) {
      throw Exception('模型请求失败: $lastErr');
    }

    final data = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    final choices = data['choices'] as List?;
    if (choices == null || choices.isEmpty) {
      throw Exception('模型未返回有效内容');
    }
    final msg = choices.first['message'] as Map<String, dynamic>?;
    String content = (msg?['content'] ?? '').toString();
    if (content.trim().isEmpty && msg?['reasoning_content'] != null) {
      content = msg!['reasoning_content'].toString();
    }
    return stripThink ? ThinkTagStreamFilter.stripAll(content) : content;
  }

  Stream<String> streamChatCompletion(
    AppSettings settings,
    List<Map<String, String>> messages, {
    String tier = 'writer',
    double temperature = 0.7,
    int? maxTokens,
    double? frequencyPenalty,
    double? presencePenalty,
    bool stripThink = true,
  }) async* {
    final cfg = resolveTier(settings, tier);
    if (cfg.baseUrl.isEmpty || cfg.apiKey.isEmpty || cfg.model.isEmpty) {
      throw Exception('请先在「模型与存储设置」中配置外接模型 Base URL、API Key 与模型名称');
    }

    final int? effMax = maxTokens == null
        ? null
        : (_isReasoningModel(cfg.model) ? (maxTokens * 2 < 2400 ? 2400 : maxTokens * 2) : maxTokens);
    final payloadMap = <String, dynamic>{
      'model': cfg.model,
      'messages': messages,
      'temperature': temperature,
      'stream': true,
      if (effMax != null) 'max_tokens': effMax,
      if (frequencyPenalty != null) 'frequency_penalty': frequencyPenalty,
      if (presencePenalty != null) 'presence_penalty': presencePenalty,
    };

    final client = http.Client();
    try {
      Future<http.StreamedResponse?> openStream() async {
        for (int attempt = 0; attempt < 4; attempt++) {
          final req = http.Request('POST', _chatUri(cfg.baseUrl));
          req.headers['Content-Type'] = 'application/json';
          req.headers['Authorization'] = 'Bearer ${cfg.apiKey}';
          req.body = jsonEncode(payloadMap);
          try {
            final resp = await client.send(req).timeout(const Duration(seconds: 60));
            if (resp.statusCode >= 200 && resp.statusCode < 300) {
              return resp;
            }
            final errBody = await resp.stream.bytesToString();
            final errLow = errBody.toLowerCase();
            if ((payloadMap.containsKey('frequency_penalty') || payloadMap.containsKey('presence_penalty')) &&
                (resp.statusCode == 400 || errLow.contains('penalty') || errLow.contains('unsupported'))) {
              payloadMap.remove('frequency_penalty');
              payloadMap.remove('presence_penalty');
              continue;
            }
            if (_isRetryableStatus(resp.statusCode) && attempt < 3) {
              await Future.delayed(Duration(milliseconds: 1200 * (attempt + 1)));
              continue;
            }
            throw Exception('流式请求失败 (${resp.statusCode}): $errBody');
          } on TimeoutException {
            if (attempt < 3) {
              await Future.delayed(Duration(milliseconds: 1200 * (attempt + 1)));
              continue;
            }
            rethrow;
          }
        }
        return null;
      }

      for (int streamPass = 0; streamPass < 2; streamPass++) {
        final streamed = await openStream();
        if (streamed == null) return;

        final filter = stripThink ? ThinkTagStreamFilter() : null;
        String buffer = '';
        String? finishReason;
        int emittedChars = 0;
        bool sawDone = false;

        await for (final chunk in streamed.stream.transform(utf8.decoder)) {
          buffer += chunk;
          final lines = buffer.split('\n');
          buffer = lines.removeLast();
          for (final rawLine in lines) {
            final line = rawLine.trim();
            if (!line.startsWith('data:')) continue;
            final payload = line.substring(5).trim();
            if (payload == '[DONE]') {
              sawDone = true;
              break;
            }
            try {
              final jsonObj = jsonDecode(payload) as Map<String, dynamic>;
              final choices = jsonObj['choices'] as List?;
              if (choices != null && choices.isNotEmpty) {
                final c0 = choices.first as Map<String, dynamic>;
                if (c0['finish_reason'] != null) {
                  finishReason = c0['finish_reason'].toString();
                }
                final delta = c0['delta'] as Map<String, dynamic>?;
                final token = delta?['content']?.toString();
                if (token != null && token.isNotEmpty) {
                  if (filter != null) {
                    final cleaned = filter.feed(token);
                    if (cleaned.isNotEmpty) {
                      emittedChars += cleaned.length;
                      yield cleaned;
                    }
                  } else {
                    emittedChars += token.length;
                    yield token;
                  }
                }
              }
            } catch (_) {}
          }
          if (sawDone) break;
        }
        if (filter != null) {
          final tail = filter.flush();
          if (tail.isNotEmpty) {
            emittedChars += tail.length;
            yield tail;
          }
        }
        if (streamPass == 0 &&
            emittedChars == 0 &&
            finishReason == 'length' &&
            payloadMap.containsKey('max_tokens')) {
          payloadMap.remove('max_tokens');
          continue;
        }
        return;
      }
    } finally {
      client.close();
    }
  }

  Future<String> testConnectivity(AppSettings settings, String tier) async {
    final cfg = resolveTier(settings, tier);
    final reply = await chatCompletion(
      settings,
      [
        {'role': 'user', 'content': '请回复：OK'}
      ],
      tier: tier,
      temperature: 0.1,
    );
    return '[${cfg.model}] 连接成功：${reply.trim()}';
  }
}

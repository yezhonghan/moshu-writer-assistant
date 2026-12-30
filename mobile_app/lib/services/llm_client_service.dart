import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models/app_models.dart';
import 'mobile_intel_log_service.dart';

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

  http.Client _sharedClient = http.Client();
  void resetSharedClientForTest() { _sharedClient = http.Client(); }

  bool _isRetryableStatus(int code) => code == 429 || code == 502 || code == 503 || code == 504;

  static const List<String> _hybridDeepSeekTokens = [
    'deepseek-flash',
    'deepseek-v4-flash',
    'deepseek-v4.1-flash',
    'deepseek-v4-pro',
    'deepseek-v3.1',
    'deepseek-v3.2',
  ];

  static const List<String> _hybridQwenTokens = [
    'qwen3',
    'qwen-flash',
    'qwen-plus',
    'qwen-turbo',
    'qwen-max',
  ];

  static bool isHybridDeepSeekModel(String model) {
    final low = model.trim().toLowerCase();
    if (low.isEmpty || low.contains('deepseek-chat') || low.contains('deepseek-reasoner')) return false;
    return _hybridDeepSeekTokens.any((t) => low.contains(t));
  }

  static bool isHybridQwenModel(String model) {
    final low = model.trim().toLowerCase();
    return _hybridQwenTokens.any((t) => low.contains(t));
  }

  static bool isDashScopeWebSearchSupported(String baseUrl, String model) {
    final baseLow = baseUrl.trim().toLowerCase();
    final modelLow = model.trim().toLowerCase();
    return baseLow.contains('dashscope') || modelLow.contains('qwen');
  }

  static ({Map<String, dynamic>? extraParams, bool? thinkingActive}) resolveThinkingControl(
    AppSettings settings,
    String tier,
    String model,
  ) {
    final mode = switch (tier) {
      'architect' => settings.architectThinkingMode,
      'fast' => settings.fastThinkingMode,
      _ => settings.writerThinkingMode,
    }
        .trim()
        .toLowerCase();
    if (mode == 'default') return (extraParams: null, thinkingActive: null);

    bool? targetEnabled;
    if (mode == 'enabled') {
      targetEnabled = true;
    } else if (mode == 'disabled') {
      targetEnabled = false;
    } else if (mode == 'auto') {
      if (isHybridDeepSeekModel(model)) {
        targetEnabled = tier == 'architect';
      }
    }
    if (targetEnabled == null) return (extraParams: null, thinkingActive: null);

    if (isHybridQwenModel(model)) {
      return (extraParams: {'enable_thinking': targetEnabled}, thinkingActive: targetEnabled);
    }
    return (
      extraParams: {
        'thinking': {'type': targetEnabled ? 'enabled' : 'disabled'},
      },
      thinkingActive: targetEnabled,
    );
  }

  bool _isReasoningModel(String model, {bool? thinkingOverride}) {
    if (thinkingOverride != null) return thinkingOverride;
    final low = model.trim().toLowerCase();
    if (low.isEmpty) return false;
    if (low.contains('reasoner') ||
        low.contains('qwq') ||
        low.contains('-thinking') ||
        low.contains('_thinking') ||
        low.contains(':thinking') ||
        low.contains('-r1') ||
        low.contains('/r1') ||
        low.contains('deepseek-flash') ||
        low.contains('deepseek-v4-flash') ||
        low.contains('deepseek-v4-pro')) {
      return true;
    }
    return low.startsWith('o1') || low.startsWith('o3') || low.startsWith('o4-');
  }

  static bool isLocalLlmUrl(String baseUrl) {
    final raw = baseUrl.trim().toLowerCase();
    if (raw.isEmpty) return false;
    final uri = Uri.tryParse(raw.contains('://') ? raw : 'http://$raw');
    final host = (uri?.host ?? '').trim().toLowerCase();
    if (host.isEmpty) return false;
    if (host == 'localhost' || host == '127.0.0.1' || host == '0.0.0.0' || host == '::1') return true;
    if (host.endsWith('.local') || host.endsWith('.lan') || host.endsWith('.home')) return true;
    if (host.startsWith('10.') || host.startsWith('192.168.')) return true;
    final m172 = RegExp(r'^172\.(\d+)\.').firstMatch(host);
    if (m172 != null) {
      final second = int.tryParse(m172.group(1) ?? '') ?? 0;
      if (second >= 16 && second <= 31) return true;
    }
    return false;
  }

  LlmEndpointConfig resolveTier(AppSettings s, String tier) {
    String url;
    String key;
    String model;
    if (tier == 'architect') {
      url = s.architectBaseUrl.trim().isNotEmpty ? s.architectBaseUrl.trim() : s.llmBaseUrl.trim();
      key = s.architectApiKey.trim().isNotEmpty ? s.architectApiKey.trim() : s.llmApiKey.trim();
      model = s.architectModel.trim().isNotEmpty ? s.architectModel.trim() : s.llmModel.trim();
    } else if (tier == 'fast') {
      url = s.fastBaseUrl.trim().isNotEmpty ? s.fastBaseUrl.trim() : s.llmBaseUrl.trim();
      key = s.fastApiKey.trim().isNotEmpty ? s.fastApiKey.trim() : s.llmApiKey.trim();
      model = s.fastModel.trim().isNotEmpty ? s.fastModel.trim() : s.llmModel.trim();
    } else {
      url = s.llmBaseUrl.trim();
      key = s.llmApiKey.trim();
      model = s.llmModel.trim();
    }
    if (key.isEmpty && isLocalLlmUrl(url)) {
      key = 'ollama';
    }
    return LlmEndpointConfig(baseUrl: url, apiKey: key, model: model);
  }

  Uri _chatUri(String baseUrl) {
    final clean = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    return Uri.parse('$clean/chat/completions');
  }

  int _readInt(Map<String, dynamic>? m, List<String> keys) {
    if (m == null) return 0;
    for (final k in keys) {
      final v = m[k];
      if (v is num && v > 0) return v.toInt();
      if (v != null) {
        final p = int.tryParse(v.toString());
        if (p != null && p > 0) return p;
      }
    }
    return 0;
  }

  ({
    int prompt,
    int completion,
    int cached,
    int cacheCreation,
    int reasoning,
    int total,
    bool hasReal,
  }) _extractUsage(dynamic usageRaw) {
    if (usageRaw is! Map) {
      return (prompt: 0, completion: 0, cached: 0, cacheCreation: 0, reasoning: 0, total: 0, hasReal: false);
    }
    final u = Map<String, dynamic>.from(usageRaw);
    final pt = _readInt(u, const ['prompt_tokens', 'input_tokens']);
    final ct = _readInt(u, const ['completion_tokens', 'output_tokens']);

    final pDetails = u['prompt_tokens_details'] is Map
        ? Map<String, dynamic>.from(u['prompt_tokens_details'] as Map)
        : (u['input_tokens_details'] is Map ? Map<String, dynamic>.from(u['input_tokens_details'] as Map) : null);
    var cached = _readInt(pDetails, const ['cached_tokens', 'cache_read_input_tokens', 'cached_content_token_count', 'prompt_cache_hit_tokens']);
    if (cached == 0) {
      cached = _readInt(u, const ['prompt_cache_hit_tokens', 'cache_read_input_tokens', 'cached_tokens', 'cached_content_token_count']);
    }
    if (cached == 0 && pt > 0) {
      final miss = _readInt(u, const ['prompt_cache_miss_tokens']);
      if (miss > 0 && miss < pt) cached = pt - miss;
    }

    var cacheCreation = _readInt(pDetails, const ['cache_creation_tokens', 'cache_creation_input_tokens']);
    if (cacheCreation == 0 && pDetails != null && pDetails['cache_creation'] is Map) {
      for (final v in (pDetails['cache_creation'] as Map).values) {
        if (v is num && v > 0) cacheCreation += v.toInt();
      }
    }
    if (cacheCreation == 0) {
      cacheCreation = _readInt(u, const ['cache_creation_input_tokens', 'prompt_cache_write_tokens', 'cache_creation_tokens']);
    }

    final cDetails = u['completion_tokens_details'] is Map
        ? Map<String, dynamic>.from(u['completion_tokens_details'] as Map)
        : (u['output_tokens_details'] is Map ? Map<String, dynamic>.from(u['output_tokens_details'] as Map) : null);
    var reasoning = _readInt(cDetails, const ['reasoning_tokens', 'thoughts_token_count']);
    if (reasoning == 0) {
      reasoning = _readInt(u, const ['reasoning_tokens', 'thoughts_token_count']);
    }

    var tot = _readInt(u, const ['total_tokens']);
    if (tot <= 0 && (pt > 0 || ct > 0)) tot = pt + ct;
    final hasReal = pt > 0 || ct > 0 || tot > 0 || cached > 0;
    return (
      prompt: pt,
      completion: ct,
      cached: cached,
      cacheCreation: cacheCreation,
      reasoning: reasoning,
      total: tot,
      hasReal: hasReal,
    );
  }

  int _estimateMessagesTokens(List<Map<String, String>> messages) {
    int chars = 0;
    for (final m in messages) {
      chars += (m['content'] ?? '').length;
    }
    return chars > 0 ? ((chars * 0.75).round().clamp(1, 10000000)) : 0;
  }

  int _estimateTextTokens(String text) =>
      text.isEmpty ? 0 : ((text.length * 0.75).round().clamp(1, 10000000));

  Future<String> chatCompletion(
    AppSettings settings,
    List<Map<String, String>> messages, {
    String tier = 'writer',
    double temperature = 0.7,
    int? maxTokens,
    double? frequencyPenalty,
    double? presencePenalty,
    bool stripThink = true,
    String scene = '',
    String sceneDetail = '',
    bool enableWebSearch = false,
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
    final thinkCtrl = resolveThinkingControl(settings, tier, cfg.model);
    final int? effMax = maxTokens == null
        ? null
        : (_isReasoningModel(cfg.model, thinkingOverride: thinkCtrl.thinkingActive)
            ? (maxTokens * 2 < 2400 ? 2400 : maxTokens * 2)
            : maxTokens);
    final useDashScopeSearch = enableWebSearch && isDashScopeWebSearchSupported(cfg.baseUrl, cfg.model);
    final payloadMap = <String, dynamic>{
      'model': cfg.model,
      'messages': messages,
      'temperature': temperature,
      'stream': false,
      if (useDashScopeSearch) 'enable_search': true,
      if (useDashScopeSearch) 'search_options': {'search_strategy': 'standard', 'enable_source': true},
      if (effMax != null) 'max_tokens': effMax,
      if (frequencyPenalty != null) 'frequency_penalty': frequencyPenalty,
      if (presencePenalty != null) 'presence_penalty': presencePenalty,
      ...?thinkCtrl.extraParams,
    };

    final sw = Stopwatch()..start();
    http.Response? res;
    Object? lastErr;
    try {
      for (int attempt = 0; attempt < 4; attempt++) {
        try {
          res = await _sharedClient
              .post(uri, headers: headers, body: jsonEncode(payloadMap))
              .timeout(Duration(seconds: isLocalLlmUrl(cfg.baseUrl) ? 240 : 90));
          if (res.statusCode >= 200 && res.statusCode < 300) {
            break;
          }
          final errLow = res.body.toLowerCase();
          if ((payloadMap.containsKey('enable_search') || payloadMap.containsKey('search_options')) &&
              (res.statusCode == 400 || errLow.contains('enable_search') || errLow.contains('search_options') || errLow.contains('unknown parameter') || errLow.contains('unrecognized') || errLow.contains('unsupported'))) {
            payloadMap.remove('enable_search');
            payloadMap.remove('search_options');
            continue;
          }
          if ((payloadMap.containsKey('thinking') || payloadMap.containsKey('enable_thinking')) &&
              (res.statusCode == 400 || errLow.contains('thinking') || errLow.contains('unknown parameter') || errLow.contains('unrecognized'))) {
            payloadMap.remove('thinking');
            payloadMap.remove('enable_thinking');
            continue;
          }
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
      final rawUJson = data['usage'] is Map ? jsonEncode(data['usage']) : '';
      final u = _extractUsage(data['usage']);
      final est = !u.hasReal;
      final pt = est ? _estimateMessagesTokens(messages) : u.prompt;
      final ct = est ? _estimateTextTokens(content) : u.completion;
      final tot = est ? (pt + ct) : (u.total > 0 ? u.total : pt + ct);
      unawaited(
        MobileIntelLogService.instance.recordLlmUsage(
          tier: tier,
          model: cfg.model,
          callType: 'chat',
          latencyMs: sw.elapsedMilliseconds,
          promptTokens: pt,
          completionTokens: ct,
          cachedTokens: u.cached,
          cacheCreationTokens: u.cacheCreation,
          reasoningTokens: u.reasoning,
          totalTokens: tot,
          usageEstimated: est,
          rawUsageJson: rawUJson,
          scene: scene,
          sceneDetail: sceneDetail,
          ok: true,
        ),
      );
      return stripThink ? ThinkTagStreamFilter.stripAll(content) : content;
    } catch (e) {
      unawaited(
        MobileIntelLogService.instance.recordLlmUsage(
          tier: tier,
          model: cfg.model,
          callType: 'chat',
          latencyMs: sw.elapsedMilliseconds,
          scene: scene,
          sceneDetail: sceneDetail,
          ok: false,
          errorMsg: e.toString(),
        ),
      );
      rethrow;
    }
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
    String scene = '',
    String sceneDetail = '',
    bool enableWebSearch = false,
  }) async* {
    final cfg = resolveTier(settings, tier);
    if (cfg.baseUrl.isEmpty || cfg.apiKey.isEmpty || cfg.model.isEmpty) {
      throw Exception('请先在「模型与存储设置」中配置外接模型 Base URL、API Key 与模型名称');
    }

    final thinkCtrl = resolveThinkingControl(settings, tier, cfg.model);
    final int? effMax = maxTokens == null
        ? null
        : (_isReasoningModel(cfg.model, thinkingOverride: thinkCtrl.thinkingActive)
            ? (maxTokens * 2 < 2400 ? 2400 : maxTokens * 2)
            : maxTokens);
    final useDashScopeSearch = enableWebSearch && isDashScopeWebSearchSupported(cfg.baseUrl, cfg.model);
    final payloadMap = <String, dynamic>{
      'model': cfg.model,
      'messages': messages,
      'temperature': temperature,
      'stream': true,
      if (useDashScopeSearch) 'enable_search': true,
      if (useDashScopeSearch) 'search_options': {'search_strategy': 'standard', 'enable_source': true},
      'stream_options': {'include_usage': true},
      if (effMax != null) 'max_tokens': effMax,
      if (frequencyPenalty != null) 'frequency_penalty': frequencyPenalty,
      if (presencePenalty != null) 'presence_penalty': presencePenalty,
      ...?thinkCtrl.extraParams,
    };

    final sw = Stopwatch()..start();
    final client = http.Client();
    int accPt = 0;
    int accCt = 0;
    int accCached = 0;
    int accCacheCreate = 0;
    int accReasoning = 0;
    int accTotal = 0;
    bool sawRealUsage = false;
    String lastRawUsageJson = '';
    int totalEmittedChars = 0;
    try {
      Future<http.StreamedResponse?> openStream() async {
        for (int attempt = 0; attempt < 5; attempt++) {
          final req = http.Request('POST', _chatUri(cfg.baseUrl));
          req.headers['Content-Type'] = 'application/json';
          req.headers['Authorization'] = 'Bearer ${cfg.apiKey}';
          req.body = jsonEncode(payloadMap);
          try {
            final timeoutSec = isLocalLlmUrl(cfg.baseUrl) ? 240 : 60;
            final resp = await client.send(req).timeout(Duration(seconds: timeoutSec));
            if (resp.statusCode >= 200 && resp.statusCode < 300) {
              return resp;
            }
            final errBody = await resp.stream.bytesToString();
            final errLow = errBody.toLowerCase();
            if ((payloadMap.containsKey('enable_search') || payloadMap.containsKey('search_options')) &&
                (resp.statusCode == 400 || errLow.contains('enable_search') || errLow.contains('search_options') || errLow.contains('unknown parameter') || errLow.contains('unrecognized') || errLow.contains('unsupported'))) {
              payloadMap.remove('enable_search');
              payloadMap.remove('search_options');
              continue;
            }
            if ((payloadMap.containsKey('thinking') || payloadMap.containsKey('enable_thinking')) &&
                (resp.statusCode == 400 || errLow.contains('thinking') || errLow.contains('unknown parameter') || errLow.contains('unrecognized'))) {
              payloadMap.remove('thinking');
              payloadMap.remove('enable_thinking');
              continue;
            }
            if ((payloadMap.containsKey('frequency_penalty') || payloadMap.containsKey('presence_penalty')) &&
                (resp.statusCode == 400 || errLow.contains('penalty') || errLow.contains('unsupported'))) {
              payloadMap.remove('frequency_penalty');
              payloadMap.remove('presence_penalty');
              continue;
            }
            if (payloadMap.containsKey('stream_options') &&
                (resp.statusCode == 400 || errLow.contains('stream_options') || errLow.contains('include_usage'))) {
              payloadMap.remove('stream_options');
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
        dynamic passUsage;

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
              if (jsonObj['usage'] != null) {
                passUsage = jsonObj['usage'];
              }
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
                      totalEmittedChars += cleaned.length;
                      yield cleaned;
                    }
                  } else {
                    emittedChars += token.length;
                    totalEmittedChars += token.length;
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
            totalEmittedChars += tail.length;
            yield tail;
          }
        }
        if (passUsage != null) {
          if (passUsage is Map) lastRawUsageJson = jsonEncode(passUsage);
          final u = _extractUsage(passUsage);
          accPt += u.prompt;
          accCt += u.completion;
          accCached += u.cached;
          accCacheCreate += u.cacheCreation;
          accReasoning += u.reasoning;
          accTotal += u.total;
          sawRealUsage = sawRealUsage || u.hasReal;
        }
        if (streamPass == 0 &&
            emittedChars == 0 &&
            finishReason == 'length' &&
            payloadMap.containsKey('max_tokens')) {
          payloadMap.remove('max_tokens');
          continue;
        }
        break;
      }

      final est = !sawRealUsage;
      if (est) {
        accPt = _estimateMessagesTokens(messages);
        accCt = totalEmittedChars > 0 ? ((totalEmittedChars * 0.75).round().clamp(1, 10000000)) : 0;
        accTotal = accPt + accCt;
      } else if (accCt == 0 && totalEmittedChars > 0) {
        accCt = (totalEmittedChars * 0.75).round().clamp(1, 10000000);
        if (accTotal < accPt + accCt) accTotal = accPt + accCt;
      }
      unawaited(
        MobileIntelLogService.instance.recordLlmUsage(
          tier: tier,
          model: cfg.model,
          callType: 'stream',
          latencyMs: sw.elapsedMilliseconds,
          promptTokens: accPt,
          completionTokens: accCt,
          cachedTokens: accCached,
          cacheCreationTokens: accCacheCreate,
          reasoningTokens: accReasoning,
          totalTokens: accTotal > 0 ? accTotal : (accPt + accCt),
          usageEstimated: est,
          rawUsageJson: lastRawUsageJson,
          scene: scene,
          sceneDetail: sceneDetail,
          ok: true,
        ),
      );
    } catch (e) {
      unawaited(
        MobileIntelLogService.instance.recordLlmUsage(
          tier: tier,
          model: cfg.model,
          callType: 'stream',
          latencyMs: sw.elapsedMilliseconds,
          scene: scene,
          sceneDetail: sceneDetail,
          ok: false,
          errorMsg: e.toString(),
        ),
      );
      rethrow;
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
      scene: 'settings.connectivity_test',
      sceneDetail: '校验 $tier 挡位',
    );
    return '[${cfg.model}] 连接成功：${reply.trim()}';
  }
}

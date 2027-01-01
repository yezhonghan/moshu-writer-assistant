import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/app_models.dart';
import '../ui/theme/app_theme.dart';
import 'bridge_handlers_projects_rag.dart';
import 'bridge_handlers_trends.dart';
import 'bridge_http_helpers.dart';
import 'desktop_bridge_store.dart';
import 'llm_client_service.dart';
import 'local_db_service.dart';
import 'mobile_intel_log_service.dart';
import 'object_storage_service.dart';
import 'storage_export_service.dart';

/// Embedded offline local HTTP bridge server running inside the Android App on loopback.
/// Serves the exact Desktop React frontend (`assets/web_dist/`) and handles `/api/*`
/// completely offline against local SQLite, LLM clients, Object Storage, and Android WebView scraping.
class LocalDesktopBridgeServer {
  LocalDesktopBridgeServer._();
  static final LocalDesktopBridgeServer instance = LocalDesktopBridgeServer._();

  HttpServer? _server;
  String? _baseUrl;
  final _db = LocalDbService.instance;
  final _store = DesktopBridgeStore.instance;
  final _llm = LlmClientService.instance;
  final _obj = ObjectStorageService.instance;
  final _storage = StorageExportService.instance;
  final _trendsHandler = BridgeTrendsHandler();
  final _projectsRagHandler = BridgeProjectsRagHandler();
  final _intelLogs = MobileIntelLogService.instance;

  String? get baseUrl => _baseUrl;
  bool get isRunning => _server != null;

  static const String _saveFileShim = '''
<script>
(function(){
  function bufToBase64(buf) {
    var bytes = new Uint8Array(buf);
    var chunks = [];
    var step = 0x8000;
    for (var i = 0; i < bytes.length; i += step) {
      chunks.push(String.fromCharCode.apply(null, bytes.subarray(i, i + step)));
    }
    return btoa(chunks.join(''));
  }
  if (!window.pywebview) {
    window.pywebview = {
      api: {
        save_text_file: async function(filename, content) {
          try {
            var res = await fetch('/api/_mobile/save-file', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ filename: filename, content: content })
            });
            var data = await res.json();
            if (!res.ok) return { ok: false, error: (data && data.detail) || ('HTTP ' + res.status) };
            return data;
          } catch (e) {
            return { ok: false, error: String(e || '保存失败') };
          }
        },
        save_binary_file: async function(filename, base64) {
          try {
            var res = await fetch('/api/_mobile/save-binary', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ filename: filename, base64: base64 })
            });
            var data = await res.json();
            if (!res.ok) return { ok: false, error: (data && data.detail) || ('HTTP ' + res.status) };
            return data;
          } catch (e) {
            return { ok: false, error: String(e || '保存失败') };
          }
        }
      }
    };
  }
  // Intercept `<a href="blob:..." download="...">` clicks in Android WebView so all Blob exports
  // (settings JSON, .json.gz full backup, RAG chunks, system logs) persist to public Download/墨枢作家助手/
  if (typeof HTMLAnchorElement !== 'undefined' && HTMLAnchorElement.prototype && !window.__moshuBlobHooked) {
    window.__moshuBlobHooked = true;
    var origClick = HTMLAnchorElement.prototype.click;
    HTMLAnchorElement.prototype.click = function() {
      try {
        var href = this.getAttribute('href') || this.href || '';
        var dlName = this.getAttribute('download') || this.download || '';
        if (href && href.indexOf('blob:') === 0 && dlName) {
          fetch(href).then(function(r) { return r.arrayBuffer(); }).then(function(buf) {
            return window.pywebview.api.save_binary_file(dlName, bufToBase64(buf));
          }).catch(function(){});
          return;
        }
      } catch (e) {}
      return origClick.apply(this, arguments);
    };
  }
})();
</script>
''';

  Future<String> ensureStarted() async {
    if (_server != null && _baseUrl != null) return _baseUrl!;
    await _store.readyDb();
    await _intelLogs.initDroughtSchedulerIfEnabled();
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = srv;
    _baseUrl = 'http://${srv.address.address}:${srv.port}/';
    srv.listen(
      (req) {
        _handleRequest(req);
      },
      onError: (_) {},
    );
    return _baseUrl!;
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    _baseUrl = null;
    if (s != null) {
      await s.close(force: true);
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final res = req.response;
    final path = req.uri.path;
    final segs = path.split('/').where((s) => s.isNotEmpty).toList();
    final sw = Stopwatch()..start();

    try {
      // Mobile native file-save shims for downloadTextFromApi() & Blob exports
      if (path == '/api/_mobile/save-file' && req.method == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final fname = (body['filename'] ?? 'export.txt').toString();
        final content = (body['content'] ?? '').toString();
        final s = await _db.getSettings();
        final savedPath = await _storage.savePlainTextFile(
          filename: fname,
          content: content,
          customDirPath: s.storageDirPath,
        );
        await BridgeHttp.sendJson(res, {'ok': true, 'path': savedPath});
        return;
      }
      if (path == '/api/_mobile/save-binary' && req.method == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final fname = (body['filename'] ?? 'export.bin').toString();
        final b64 = (body['base64'] ?? '').toString();
        final bytes = base64Decode(b64);
        final s = await _db.getSettings();
        final savedPath = await _storage.saveBinaryFile(
          filename: fname,
          bytes: bytes,
          customDirPath: s.storageDirPath,
        );
        await BridgeHttp.sendJson(res, {'ok': true, 'path': savedPath});
        return;
      }

      bool handled = false;
      if (path == '/api/_mobile/theme') {
        if (req.method == 'GET') {
          await BridgeHttp.sendJson(res, {
            'theme': AppTheme.themeModeNotifier.value == ThemeMode.dark ? 'dark' : 'light',
            'preset': AppTheme.themePresetNotifier.value,
          });
          return;
        }
        if (req.method == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final target = (body['theme'] ?? 'light').toString().trim().toLowerCase();
          final wantsDark = target == 'dark';
          final isDark = AppTheme.themeModeNotifier.value == ThemeMode.dark;
          if (wantsDark != isDark) {
            AppTheme.toggleDarkMode();
          }
          await BridgeHttp.sendJson(res, {
            'ok': true,
            'theme': AppTheme.themeModeNotifier.value == ThemeMode.dark ? 'dark' : 'light',
            'preset': AppTheme.themePresetNotifier.value,
          });
          return;
        }
      }
      if (path.startsWith('/api/settings')) {
        handled = await _handleSettings(req, path);
      } else if (path.startsWith('/api/tasks')) {
        handled = await _handleTasks(req, path, segs);
      } else if (path.startsWith('/api/trends')) {
        handled = await _trendsHandler.handle(req, path, segs);
      } else if (path.startsWith('/api/projects') || path.startsWith('/api/rag') || path.startsWith('/api/writer')) {
        handled = await _projectsRagHandler.handle(req, path, segs);
      }

      if (handled) {
        sw.stop();
        if (sw.elapsedMilliseconds >= 1000 && !MobileIntelLogService.isSlowLogExcludedPath(path)) {
          await _intelLogs.recordLog(
            '离线桥接慢请求 ${sw.elapsedMilliseconds} ms: ${req.method} $path',
            level: 'SLOW',
            category: 'slow_request',
            source: 'LocalDesktopBridgeServer',
            context: {
              'elapsed_ms': sw.elapsedMilliseconds,
              'method': req.method,
              'path': path,
              'query': req.uri.query,
            },
          );
        }
        return;
      }

      if (path.startsWith('/api/')) {
        await _intelLogs.recordLog(
          '离线桥接未实现接口 404: ${req.method} $path',
          level: 'WARNING',
          category: 'api_error',
          source: 'LocalDesktopBridgeServer',
          context: {'method': req.method, 'path': path},
        );
        await BridgeHttp.sendError(res, 404, '离线桥接暂未实现的接口：$path');
        return;
      }

      // Serve Desktop React static bundle from Flutter assets (`assets/web_dist/`)
      await _serveStaticAsset(req, path);
    } catch (e, st) {
      sw.stop();
      await _intelLogs.recordLog(
        '离线桥接异常 ${req.method} $path: $e',
        level: 'ERROR',
        category: 'api_error',
        source: 'LocalDesktopBridgeServer',
        detail: st.toString(),
        context: {'method': req.method, 'path': path, 'elapsed_ms': sw.elapsedMilliseconds},
      );
      try {
        await BridgeHttp.sendError(res, 500, e.toString().replaceFirst('Exception: ', ''));
      } catch (_) {}
    }
  }

  Future<Map<String, dynamic>> _testEmbeddingConnectivity(AppSettings s) async {
    final mode = ((await _db.getSettingValue('embedding_mode')) ?? 'local_hybrid').trim();
    if (mode != 'api') {
      return {
        'ok': true,
        'model': 'local_hybrid',
        'reply': '本地中文分词 + FTS5 混合检索就绪（无需 API）',
      };
    }
    final rawBase = ((await _db.getSettingValue('embedding_base_url')) ?? '').trim();
    final base = (rawBase.isNotEmpty ? rawBase : s.llmBaseUrl).replaceAll(RegExp(r'/+$'), '');
    final rawKey = ((await _db.getSettingValue('embedding_api_key')) ?? '').trim();
    final key = rawKey.isNotEmpty ? rawKey : s.llmApiKey.trim();
    final rawModel = ((await _db.getSettingValue('embedding_model')) ?? '').trim();
    final model = rawModel.isNotEmpty ? rawModel : 'text-embedding-3-small';
    if (base.isEmpty || key.isEmpty) {
      return {'ok': false, 'model': model, 'reply': 'Embedding API Key 或 Base URL 未配置'};
    }
    final uri = Uri.parse(base.endsWith('/embeddings') ? base : '$base/embeddings');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    final sw = Stopwatch()..start();
    try {
      final hReq = await client.postUrl(uri);
      hReq.headers.contentType = ContentType.json;
      hReq.headers.set('Authorization', 'Bearer $key');
      hReq.write(jsonEncode({'model': model, 'input': ['连通性测试']}));
      final hRes = await hReq.close().timeout(const Duration(seconds: 20));
      final txt = await utf8.decodeStream(hRes);
      if (hRes.statusCode >= 400) {
        final err = 'HTTP ${hRes.statusCode}: ${txt.length > 160 ? txt.substring(0, 160) : txt}';
        unawaited(_intelLogs.recordLlmUsage(
          tier: 'embedding',
          model: model,
          callType: 'embedding',
          latencyMs: sw.elapsedMilliseconds,
          scene: 'settings.embedding_test',
          sceneDetail: 'E1向量接口测试',
          ok: false,
          errorMsg: err,
        ));
        return {'ok': false, 'model': model, 'reply': err};
      }
      final parsed = jsonDecode(txt);
      int dim = 0;
      int pt = 0;
      int tot = 0;
      if (parsed is Map) {
        if (parsed['data'] is List && (parsed['data'] as List).isNotEmpty) {
          final first = (parsed['data'] as List).first;
          if (first is Map && first['embedding'] is List) {
            dim = (first['embedding'] as List).length;
          }
        }
        if (parsed['usage'] is Map) {
          final u = parsed['usage'] as Map;
          pt = (u['prompt_tokens'] as num?)?.toInt() ?? 0;
          tot = (u['total_tokens'] as num?)?.toInt() ?? pt;
        }
      }
      unawaited(_intelLogs.recordLlmUsage(
        tier: 'embedding',
        model: model,
        callType: 'embedding',
        latencyMs: sw.elapsedMilliseconds,
        promptTokens: pt > 0 ? pt : 5,
        totalTokens: tot > 0 ? tot : (pt > 0 ? pt : 5),
        usageEstimated: pt <= 0,
        scene: 'settings.embedding_test',
        sceneDetail: 'E1向量接口测试',
        ok: true,
      ));
      return {'ok': true, 'model': model, 'reply': '向量接口连通成功（维度 $dim）'};
    } catch (e) {
      unawaited(_intelLogs.recordLlmUsage(
        tier: 'embedding',
        model: model,
        callType: 'embedding',
        latencyMs: sw.elapsedMilliseconds,
        scene: 'settings.embedding_test',
        sceneDetail: 'E1向量接口测试',
        ok: false,
        errorMsg: e.toString(),
      ));
      return {'ok': false, 'model': model, 'reply': e.toString()};
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> _handleSettings(HttpRequest req, String path) async {
    final m = req.method;
    final res = req.response;

    if (path == '/api/settings' && m == 'GET') {
      final s = await _db.getSettings();
      await BridgeHttp.sendJson(res, {
        'llm_base_url': s.llmBaseUrl,
        'llm_api_key': s.llmApiKey,
        'llm_model': s.llmModel,
        'architect_llm_base_url': s.architectBaseUrl,
        'architect_llm_api_key': s.architectApiKey,
        'architect_llm_model': s.architectModel,
        'fast_llm_base_url': s.fastBaseUrl,
        'fast_llm_api_key': s.fastApiKey,
        'fast_llm_model': s.fastModel,
        'architect_thinking_mode': s.architectThinkingMode,
        'writer_thinking_mode': s.writerThinkingMode,
        'fast_thinking_mode': s.fastThinkingMode,
        'embedding_mode': (await _db.getSettingValue('embedding_mode')) ?? 'local_hybrid',
        'embedding_base_url': (await _db.getSettingValue('embedding_base_url')) ?? 'https://api.openai.com/v1',
        'embedding_api_key': (await _db.getSettingValue('embedding_api_key')) ?? '',
        'embedding_model': (await _db.getSettingValue('embedding_model')) ?? 'text-embedding-3-small',
        'compliance_enabled': s.complianceEnabled ? 'true' : 'false',
        'reviews_in_ai_enabled': s.reviewsInAiEnabled ? 'true' : 'false',
      });
      return true;
    }

    if (path == '/api/settings' && m == 'PUT') {
      final body = await BridgeHttp.readJsonBody(req);
      final cur = await _db.getSettings();
      final mergedMap = <String, String>{...cur.toSettingsMap()};
      body.forEach((k, v) {
        if (v != null) mergedMap[k] = v.toString();
      });
      for (final ek in const ['embedding_mode', 'embedding_base_url', 'embedding_api_key', 'embedding_model']) {
        if (body.containsKey(ek)) {
          await _db.setSettingValue(ek, (body[ek] ?? '').toString().trim());
        }
      }
      final updated = AppSettings.fromMap(mergedMap);
      await _db.saveSettings(updated);
      await BridgeHttp.sendJson(res, {
        'llm_base_url': updated.llmBaseUrl,
        'llm_api_key': updated.llmApiKey,
        'llm_model': updated.llmModel,
        'architect_llm_base_url': updated.architectBaseUrl,
        'architect_llm_api_key': updated.architectApiKey,
        'architect_llm_model': updated.architectModel,
        'fast_llm_base_url': updated.fastBaseUrl,
        'fast_llm_api_key': updated.fastApiKey,
        'fast_llm_model': updated.fastModel,
        'architect_thinking_mode': updated.architectThinkingMode,
        'writer_thinking_mode': updated.writerThinkingMode,
        'fast_thinking_mode': updated.fastThinkingMode,
        'embedding_mode': (await _db.getSettingValue('embedding_mode')) ?? 'local_hybrid',
        'embedding_base_url': (await _db.getSettingValue('embedding_base_url')) ?? 'https://api.openai.com/v1',
        'embedding_api_key': (await _db.getSettingValue('embedding_api_key')) ?? '',
        'embedding_model': (await _db.getSettingValue('embedding_model')) ?? 'text-embedding-3-small',
        'compliance_enabled': updated.complianceEnabled ? 'true' : 'false',
        'reviews_in_ai_enabled': updated.reviewsInAiEnabled ? 'true' : 'false',
      });
      return true;
    }

    if (path == '/api/settings/local-models' && m == 'GET') {
      final baseUrl = (req.uri.queryParameters['base_url'] ?? 'http://127.0.0.1:11434/v1').trim();
      await BridgeHttp.sendJson(res, {'ok': true, 'base_url': baseUrl, 'models': const []});
      return true;
    }
    if (path == '/api/settings/test' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final tier = (body['tier'] ?? 'writer').toString();
      final s = await _db.getSettings();
      if (tier == 'all') {
        final results = <String, Map<String, dynamic>>{};
        for (final t in const ['architect', 'writer', 'fast']) {
          try {
            final reply = await _llm.testConnectivity(s, t);
            results[t] = {'ok': true, 'model': _llm.resolveTier(s, t).model, 'reply': reply};
          } catch (e) {
            results[t] = {'ok': false, 'model': _llm.resolveTier(s, t).model, 'reply': e.toString()};
          }
        }
        results['embedding'] = await _testEmbeddingConnectivity(s);
        await BridgeHttp.sendJson(res, {
          'ok': results.values.every((r) => r['ok'] == true),
          'results': results,
        });
        return true;
      }
      if (tier == 'embedding') {
        final emb = await _testEmbeddingConnectivity(s);
        if (emb['ok'] == true) {
          await BridgeHttp.sendJson(res, emb);
        } else {
          await BridgeHttp.sendError(res, 400, (emb['reply'] ?? 'Embedding 连通失败').toString());
        }
        return true;
      }
      try {
        final reply = await _llm.testConnectivity(s, tier);
        await BridgeHttp.sendJson(res, {'ok': true, 'model': _llm.resolveTier(s, tier).model, 'reply': reply});
      } catch (e) {
        await BridgeHttp.sendError(res, 400, e.toString().replaceFirst('Exception: ', ''));
      }
      return true;
    }

    if (path == '/api/settings/llm-metrics/export' && m == 'GET') {
      final qp = req.uri.queryParameters;
      final fmt = (qp['format'] ?? 'csv').trim().toLowerCase();
      final days = int.tryParse(qp['days'] ?? '');
      final exp = await _intelLogs.exportLlmUsage(
        fmt: fmt == 'json' ? 'json' : 'csv',
        days: days,
        startDate: qp['start_date'] ?? '',
        endDate: qp['end_date'] ?? '',
        model: qp['model'] ?? '',
        scene: qp['scene'] ?? '',
        category: qp['category'] ?? '',
        tier: qp['tier'] ?? '',
        status: qp['status'] ?? '',
        q: qp['q'] ?? '',
      );
      res.statusCode = 200;
      res.headers.set('Content-Type', exp.contentType);
      res.headers.set('Content-Disposition', 'attachment; filename="${exp.filename}"');
      res.add(utf8.encode(exp.content));
      await res.close();
      return true;
    }

    if (path == '/api/settings/llm-metrics') {
      final qp = req.uri.queryParameters;
      if (m == 'GET') {
        final limit = int.tryParse(qp['limit'] ?? '100') ?? 100;
        final offset = int.tryParse(qp['offset'] ?? '0') ?? 0;
        final days = int.tryParse(qp['days'] ?? '');
        final summary = await _intelLogs.getLlmMetricsSummary(
          limit: limit,
          offset: offset,
          days: days,
          startDate: qp['start_date'] ?? '',
          endDate: qp['end_date'] ?? '',
          model: qp['model'] ?? '',
          scene: qp['scene'] ?? '',
          category: qp['category'] ?? '',
          tier: qp['tier'] ?? '',
          status: qp['status'] ?? '',
          q: qp['q'] ?? '',
        );
        await BridgeHttp.sendJson(res, summary);
        return true;
      }
      if (m == 'DELETE') {
        final keepDays = int.tryParse(qp['keep_days'] ?? '');
        final deleted = await _intelLogs.clearLlmMetrics(keepDays: keepDays);
        await BridgeHttp.sendJson(res, {'ok': true, 'deleted': deleted});
        return true;
      }
    }

    if (path == '/api/settings/llm-pricing') {
      if (m == 'GET') {
        final rules = await _intelLogs.loadLlmPricingRules();
        await BridgeHttp.sendJson(res, {'rules': rules});
        return true;
      }
      if (m == 'PUT') {
        final body = await BridgeHttp.readJsonBody(req);
        final saved = await _intelLogs.saveLlmPricingRules((body['rules'] as List?) ?? const []);
        await BridgeHttp.sendJson(res, {'ok': true, 'rules': saved});
        return true;
      }
      if (m == 'DELETE') {
        final restored = await _intelLogs.resetLlmPricingRules();
        await BridgeHttp.sendJson(res, {'ok': true, 'rules': restored});
        return true;
      }
    }

    if (path == '/api/settings/storage') {
      if (m == 'GET') {
        final s = await _db.getSettings();
        await BridgeHttp.sendJson(res, {
          'pg_dsn': s.remoteDbUrl,
          'obj_provider': s.objProvider,
          'obj_endpoint': s.objEndpoint,
          'obj_bucket': s.objBucket,
          'obj_region': s.objRegion,
          'obj_access_key': s.objAccessKey,
          'obj_secret_key': s.objSecretKey,
          'auto_cloud_sync': s.autoCloudSync ? 'true' : 'false',
        });
        return true;
      }
      if (m == 'PUT') {
        final body = await BridgeHttp.readJsonBody(req);
        final cur = await _db.getSettings();
        cur.remoteDbUrl = (body['pg_dsn'] ?? cur.remoteDbUrl).toString().trim();
        cur.objProvider = (body['obj_provider'] ?? cur.objProvider).toString().trim();
        cur.objEndpoint = (body['obj_endpoint'] ?? cur.objEndpoint).toString().trim();
        cur.objBucket = (body['obj_bucket'] ?? cur.objBucket).toString().trim();
        cur.objRegion = (body['obj_region'] ?? cur.objRegion).toString().trim();
        cur.objAccessKey = (body['obj_access_key'] ?? cur.objAccessKey).toString().trim();
        cur.objSecretKey = (body['obj_secret_key'] ?? cur.objSecretKey).toString().trim();
        if (body.containsKey('auto_cloud_sync')) {
          final rawA = (body['auto_cloud_sync'] ?? 'true').toString().trim().toLowerCase();
          cur.autoCloudSync = rawA != 'false' && rawA != '0' && rawA != 'off';
        }
        if (cur.storageMode == 'local' && cur.objEndpoint.isNotEmpty && cur.objBucket.isNotEmpty) {
          cur.storageMode = 'object_storage';
        }
        await _db.saveSettings(cur);
        await BridgeHttp.sendJson(res, {
          'pg_dsn': cur.remoteDbUrl,
          'obj_provider': cur.objProvider,
          'obj_endpoint': cur.objEndpoint,
          'obj_bucket': cur.objBucket,
          'obj_region': cur.objRegion,
          'obj_access_key': cur.objAccessKey,
          'obj_secret_key': cur.objSecretKey,
          'auto_cloud_sync': cur.autoCloudSync ? 'true' : 'false',
        });
        return true;
      }
    }

    if (path == '/api/settings/object-storage/test' && m == 'POST') {
      final s = await _db.getSettings();
      final bytes = utf8.encode('moshu-writer-app object storage ok');
      final url = await _obj.uploadBytes(
        settings: s,
        objectKey: 'moshu_writer_probe.txt',
        data: bytes,
        contentType: 'text/plain; charset=utf-8',
      );
      if (s.storageMode != 'object_storage') {
        s.storageMode = 'object_storage';
        await _db.saveSettings(s);
      }
      await BridgeHttp.sendJson(res, {'ok': true, 'url': url, 'key': 'moshu_writer_probe.txt', 'size': bytes.length});
      return true;
    }

    if (path == '/api/settings/object-storage/sync-push' && m == 'POST') {
      final s = await _db.getSettings();
      final pCnt = await _obj.pushWorkspaceToCloud(s, _db);
      int rCnt = 0;
      try {
        rCnt = await _obj.pushRagLibraryToCloud(s, _db);
      } catch (_) {}
      try {
        await _obj.pushDeconstructCacheToCloud(s);
      } catch (_) {}
      int usageCnt = 0;
      try {
        usageCnt = await _obj.pushLlmUsageToCloud(s);
      } catch (_) {}
      if (s.storageMode != 'object_storage') {
        s.storageMode = 'object_storage';
        await _db.saveSettings(s);
      }
      await BridgeHttp.sendJson(res, {
        'ok': true,
        'projects_count': pCnt,
        'chapters_count': 0,
        'rag_books_count': rCnt,
        'usage_logs_count': usageCnt,
      });
      return true;
    }

    if (path == '/api/settings/object-storage/sync-pull' && m == 'POST') {
      final force = req.uri.queryParameters['force'] == 'true' || req.uri.queryParameters['force'] == '1';
      final s = await _db.getSettings();
      final pCnt = await _obj.pullWorkspaceFromCloud(s, _db, force: force);
      final disc = await _obj.pullAllDiscoveryFromCloud(s, _db, force: force);
      try {
        await _obj.pullDeconstructCacheFromCloud(s, force: force);
      } catch (_) {}
      int usageAdded = 0;
      try {
        usageAdded = await _obj.pullLlmUsageFromCloud(s, force: force);
      } catch (_) {}
      if (s.storageMode != 'object_storage') {
        s.storageMode = 'object_storage';
        await _db.saveSettings(s);
      }
      await BridgeHttp.sendJson(res, {
        'ok': true,
        'projects_count': pCnt,
        'chapters_count': 0,
        'rag_books_count': disc['rag_books'] ?? 0,
        'reports_count': disc['book_reports'] ?? 0,
        'rank_lists_count': disc['rank_lists'] ?? 0,
        'usage_logs_added': usageAdded,
      });
      return true;
    }

    if (path == '/api/settings/data/export' && m == 'GET') {
      final data = await _db.exportFullBackupJson();
      final gz = GZipEncoder().encode(utf8.encode(jsonEncode(data)));
      res.statusCode = 200;
      res.headers.contentType = ContentType('application', 'gzip');
      res.headers.set('Content-Disposition', 'attachment; filename="moshu_full_backup.json.gz"');
      res.add(gz);
      await res.close();
      return true;
    }

    if (path == '/api/settings/data/import' && m == 'POST') {
      final mp = await BridgeHttp.readMultipart(req);
      final summary = await _db.importFullBackupBytes(mp.fileBytes ?? []);
      await BridgeHttp.sendJson(res, {'ok': true, ...summary});
      return true;
    }

    if (path == '/api/settings/export' && m == 'GET') {
      final s = await _db.getSettings();
      final redact = req.uri.queryParameters['redact_secrets'] == 'true';
      final map = s.toSettingsMap();
      map['pg_dsn'] = s.remoteDbUrl;
      map['embedding_mode'] = (await _db.getSettingValue('embedding_mode')) ?? 'local_hybrid';
      map['embedding_base_url'] = (await _db.getSettingValue('embedding_base_url')) ?? 'https://api.openai.com/v1';
      map['embedding_api_key'] = (await _db.getSettingValue('embedding_api_key')) ?? '';
      map['embedding_model'] = (await _db.getSettingValue('embedding_model')) ?? 'text-embedding-3-small';
      final savedPricing = (await _db.getSettingValue('llm_pricing_rules_json'))?.trim() ?? '';
      map['llm_pricing_rules_json'] = savedPricing.isNotEmpty
          ? savedPricing
          : jsonEncode(await _intelLogs.loadLlmPricingRules());
      if (redact) {
        for (final k in map.keys.toList()) {
          final low = k.toLowerCase();
          if (map[k]!.isNotEmpty &&
              (low.contains('key') || low.contains('secret') || low.contains('token') || low.contains('dsn'))) {
            map[k] = '***REDACTED***';
          }
        }
      }
      await BridgeHttp.sendJson(res, {'app': 'moshu_writer_settings', 'redacted': redact, 'settings': map});
      return true;
    }

    if (path == '/api/settings/import' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final raw = body['settings'] is Map ? Map<String, dynamic>.from(body['settings'] as Map) : body;
      final norm = AppSettings.normalizeImportedMap(raw);
      final s = AppSettings.fromMap(norm);
      await _db.saveSettings(s);
      for (final ek in const ['embedding_mode', 'embedding_base_url', 'embedding_api_key', 'embedding_model']) {
        if (norm.containsKey(ek)) {
          await _db.setSettingValue(ek, norm[ek]!);
        }
      }
      if (raw.containsKey('llm_pricing_rules_json')) {
        final rawPricing = raw['llm_pricing_rules_json'];
        final pricingStr = rawPricing is List ? jsonEncode(rawPricing) : (rawPricing ?? '').toString().trim();
        await _db.setSettingValue('llm_pricing_rules_json', pricingStr);
      }
      await BridgeHttp.sendJson(res, {'ok': true, 'settings': s.toSettingsMap()});
      return true;
    }

    if (path == '/api/settings/pg/sql' && m == 'GET') {
      await BridgeHttp.sendJson(res, {'sql': '-- Android offline mode uses built-in SQLite + Object Storage cloud sync.'});
      return true;
    }

    // System diagnostic logs endpoints (100% parity with Desktop/Web SettingsView)
    if (path == '/api/settings/logs' && m == 'GET') {
      final q = req.uri.queryParameters;
      final data = await _intelLogs.listLogs(
        level: q['level'] ?? '',
        category: q['category'] ?? '',
        q: q['q'] ?? '',
        sortBy: q['sort_by'] ?? 'recent',
        limit: int.tryParse(q['limit'] ?? '120') ?? 120,
        offset: int.tryParse(q['offset'] ?? '0') ?? 0,
      );
      await BridgeHttp.sendJson(res, data);
      return true;
    }
    if (path == '/api/settings/logs/unread' && m == 'GET') {
      final sid = int.tryParse(req.uri.queryParameters['since_id'] ?? '0') ?? 0;
      await BridgeHttp.sendJson(res, await _intelLogs.getUnreadAlerts(sinceId: sid));
      return true;
    }
    if (path == '/api/settings/logs/client' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final id = await _intelLogs.recordLog(
        (body['message'] ?? 'Frontend Error').toString(),
        level: (body['level'] ?? 'ERROR').toString(),
        category: (body['category'] ?? 'frontend').toString(),
        source: (body['source'] ?? 'frontend').toString(),
        detail: (body['detail'] ?? '').toString(),
        context: body['context'] is Map ? Map<String, dynamic>.from(body['context'] as Map) : null,
      );
      await BridgeHttp.sendJson(res, {'ok': true, 'id': id});
      return true;
    }
    if (path == '/api/settings/logs/export' && m == 'GET') {
      final q = req.uri.queryParameters;
      final exp = await _intelLogs.exportLogs(
        fmt: q['format'] ?? 'md',
        level: q['level'] ?? '',
        category: q['category'] ?? '',
        q: q['q'] ?? '',
        limit: int.tryParse(q['limit'] ?? '500') ?? 500,
      );
      res.statusCode = 200;
      res.headers.set('Content-Type', exp.contentType);
      res.headers.set('Content-Disposition', 'attachment; filename="${exp.filename}"');
      res.add(utf8.encode(exp.content));
      await res.close();
      return true;
    }
    if (path == '/api/settings/logs' && m == 'DELETE') {
      final deleted = await _intelLogs.clearLogs();
      await BridgeHttp.sendJson(res, {'ok': true, 'deleted': deleted});
      return true;
    }

    return false;
  }

  Future<bool> _handleTasks(HttpRequest req, String path, List<String> segs) async {
    final m = req.method;
    final res = req.response;
    if (path == '/api/tasks' && m == 'GET') {
      final status = req.uri.queryParameters['status'] ?? 'all';
      final limit = int.tryParse(req.uri.queryParameters['limit'] ?? '40') ?? 40;
      await BridgeHttp.sendJson(res, await _store.listTasks(status: status, limit: limit));
      return true;
    }
    if (path == '/api/tasks/clear-finished' && m == 'POST') {
      final db = await _store.readyDb();
      final removed = await db.delete('background_tasks', where: "status IN ('done', 'error', 'cancelled')");
      await BridgeHttp.sendJson(res, {'ok': true, 'removed': removed});
      return true;
    }
    if (segs.length >= 3 && segs[1] == 'tasks') {
      final tid = Uri.decodeComponent(segs[2]);
      if (segs.length == 4 && segs[3] == 'cancel' && m == 'POST') {
        await _store.updateTask(tid, status: 'cancelled', detail: '用户已取消任务');
        await BridgeHttp.sendJson(res, {'ok': true});
        return true;
      }
      if (segs.length == 3 && m == 'DELETE') {
        final db = await _store.readyDb();
        await db.delete('background_tasks', where: 'id = ?', whereArgs: [tid]);
        await BridgeHttp.sendJson(res, {'ok': true});
        return true;
      }
    }
    return false;
  }

  Future<void> _serveStaticAsset(HttpRequest req, String path) async {
    final res = req.response;
    var rel = path == '/' || path.isEmpty ? 'index.html' : path.replaceFirst(RegExp(r'^/+'), '');
    if (rel.contains('..')) {
      await BridgeHttp.sendError(res, 400, 'Invalid path');
      return;
    }

    ByteData? data;
    try {
      data = await rootBundle.load('assets/web_dist/$rel');
    } catch (_) {
      // SPA fallback to index.html
      rel = 'index.html';
      try {
        data = await rootBundle.load('assets/web_dist/index.html');
      } catch (_) {
        data = null;
      }
    }

    if (data == null) {
      res.statusCode = 404;
      res.headers.contentType = ContentType.html;
      res.write('<html><body><h3>Desktop web bundle not found in assets/web_dist/.</h3></body></html>');
      await res.close();
      return;
    }

    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final mime = _mimeTypeFor(rel);
    res.statusCode = 200;
    res.headers.set('Content-Type', mime);
    if (rel == 'index.html') {
      res.headers.set('Cache-Control', 'no-cache');
      var html = utf8.decode(bytes, allowMalformed: true);
      final vw = int.tryParse(req.uri.queryParameters['vw'] ?? '') ?? 0;
      if (vw > 0 && vw < 1440) {
        final scale = (vw / 1440.0).clamp(0.55, 1.0).toStringAsFixed(4);
        html = html.replaceFirst(
          RegExp(r'<meta\s+name="viewport"[^>]*>'),
          '<meta name="viewport" content="width=1440, initial-scale=$scale, minimum-scale=$scale, maximum-scale=2.0, user-scalable=no" />',
        );
      }
      final currentTheme = AppTheme.themeModeNotifier.value == ThemeMode.dark ? 'dark' : 'light';
      final themeSyncScript = '''
<script>
(function(){
  try {
    var initTheme = '$currentTheme';
    try { localStorage.setItem('moshu:theme', initTheme); } catch(_){}
    try { document.documentElement.setAttribute('data-theme', initTheme); } catch(_){}
    var origSet = localStorage.setItem.bind(localStorage);
    localStorage.setItem = function(k, v) {
      origSet(k, v);
      if (k === 'moshu:theme') {
        try {
          fetch('/api/_mobile/theme', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ theme: String(v || 'light') })
          }).catch(function(){});
        } catch(_){}
      }
    };
  } catch(_){}
})();
</script>''';
      final shimWithTheme = '$_saveFileShim$themeSyncScript';
      final injected = html.contains('</head>')
          ? html.replaceFirst('</head>', '$shimWithTheme</head>')
          : '$shimWithTheme$html';
      res.add(utf8.encode(injected));
    } else {
      res.headers.set('Cache-Control', 'public, max-age=86400');
      res.add(bytes);
    }
    await res.close();
  }

  static String _mimeTypeFor(String path) {
    final low = path.toLowerCase();
    if (low.endsWith('.html')) return 'text/html; charset=utf-8';
    if (low.endsWith('.js') || low.endsWith('.mjs')) return 'application/javascript; charset=utf-8';
    if (low.endsWith('.css')) return 'text/css; charset=utf-8';
    if (low.endsWith('.svg')) return 'image/svg+xml';
    if (low.endsWith('.json')) return 'application/json; charset=utf-8';
    if (low.endsWith('.png')) return 'image/png';
    if (low.endsWith('.jpg') || low.endsWith('.jpeg')) return 'image/jpeg';
    if (low.endsWith('.ico')) return 'image/x-icon';
    if (low.endsWith('.woff2')) return 'font/woff2';
    return 'application/octet-stream';
  }
}

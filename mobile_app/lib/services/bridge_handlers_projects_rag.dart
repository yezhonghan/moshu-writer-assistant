import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import '../models/app_models.dart';
import 'bridge_http_helpers.dart';
import 'bridge_safety_guard.dart';
import 'desktop_bridge_store.dart';
import 'llm_client_service.dart';
import 'local_db_service.dart';
import 'object_storage_service.dart';
import 'storage_export_service.dart';
import 'sync_codec.dart';
import 'webnovel_engine.dart';

/// Handles `/api/projects/*`, `/api/rag/*`, and `/api/writer/*` offline on Android
/// backed by local SQLite, [LlmClientService], [WebnovelEngine], and [ObjectStorageService].
class BridgeProjectsRagHandler {
  final _db = LocalDbService.instance;
  final _store = DesktopBridgeStore.instance;
  final _guard = BridgeSafetyGuard.instance;
  final _llm = LlmClientService.instance;
  final _obj = ObjectStorageService.instance;
  final _storage = StorageExportService.instance;

  final Map<String, Map<String, dynamic>> _ragJobs = {};
  final Set<String> _cancelledRagJobs = {};
  int _ragJobSeq = 0;

  Future<T> _runTrackedTask<T>({
    required String taskType,
    required String title,
    required Future<T> Function() body,
    String detail = '任务执行中...',
    String doneDetail = '任务已完成',
  }) async {
    final tid = '${taskType}_${DateTime.now().microsecondsSinceEpoch}';
    try {
      await _store.createTask(id: tid, taskType: taskType, title: title, detail: detail, progress: 15);
    } catch (_) {}
    try {
      final result = await body();
      try {
        await _store.updateTask(tid, status: 'done', progress: 100, detail: doneDetail);
      } catch (_) {}
      return result;
    } catch (e) {
      try {
        await _store.updateTask(tid, status: 'error', detail: '执行失败：$e', errorMsg: e.toString());
      } catch (_) {}
      rethrow;
    }
  }

  static int? _asInt(Object? v) {
    if (v is num) return v.toInt();
    if (v is String) return num.tryParse(v.trim())?.toInt();
    return null;
  }

  static double? _asDouble(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return num.tryParse(v.trim())?.toDouble();
    return null;
  }

  Future<int> _deepAnalyzePendingChunks(int bookId, {int maxChunks = 40, String? jobId}) async {
    final settings = await _db.getSettings();
    final pending = await _db.listPendingAnalyzeChunks(bookId, limit: maxChunks);
    int analyzed = 0;
    for (int i = 0; i < pending.length; i++) {
      if (jobId != null && _cancelledRagJobs.contains(jobId)) {
        break;
      }
      final ch = pending[i];
      if (ch.id == null) continue;
      if (jobId != null && _ragJobs.containsKey(jobId)) {
        final pct = (((i + 1) / pending.length) * 90 + 5).round().clamp(5, 96);
        _ragJobs[jobId]!['progress'] = pct;
        _ragJobs[jobId]!['detail'] = '正在深度拆解切片 ${i + 1}/${pending.length}（${ch.chapterTitle}）...';
        await _store.updateTask(jobId, progress: pct, detail: _ragJobs[jobId]!['detail'].toString());
      }
      try {
        final snippet = ch.content.length > 1800 ? ch.content.substring(0, 1800) : ch.content;
        final raw = await _llm.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '你是资深网文拉片编辑。请提取该小说切片的叙事技法与情绪标签，严格返回 JSON：{"summary":"50字内剧情功能概要","tags":["标签1","标签2"],"technique":"核心写法亮点","emotion":"核心情绪张力","action":"动作描写特征","dialogue_style":"台词质感"}',
            },
            {'role': 'user', 'content': '章节：${ch.chapterTitle}\n\n$snippet'},
          ],
          tier: 'fast',
          temperature: 0.25,
          scene: 'rag.chunk_deep_analyze',
          sceneDetail: ch.chapterTitle,
        );
        final obj = BridgeHttp.extractJsonObject(raw);
        final summary = (obj['summary'] ?? '').toString().trim().isNotEmpty
            ? obj['summary'].toString().trim()
            : ch.summary;
        final tags = ((obj['tags'] as List?) ?? ch.tags).map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList();
        final dims = <String, String>{...ch.dimensions};
        for (final dk in const ['technique', 'emotion', 'action', 'dialogue_style', 'scene', 'characters', 'plot']) {
          final v = (obj[dk] ?? '').toString().trim();
          if (v.isNotEmpty) dims[dk] = v;
        }
        await _db.updateChunkAnalysis(
          chunkId: ch.id!,
          bookId: bookId,
          summary: summary,
          tags: tags.isNotEmpty ? tags : ch.tags,
          dimensions: dims,
        );
        analyzed++;
      } catch (_) {}
    }
    return analyzed;
  }

  Map<String, dynamic> _projToJson(NovelProject p, {List<Chapter>? chapters}) => {
        'id': p.id ?? 0,
        'title': p.title,
        'genre': p.genre,
        'logline': p.logline,
        'outline_style': p.outlineStyle,
        'world_bible': p.worldBible,
        'character_matrix': p.characterMatrix,
        'total_outline': p.totalOutline,
        'volume_outlines': p.volumeOutlines,
        'style_fingerprint': p.styleFingerprint,
        'benchmark_report_id': p.benchmarkReportId,
        'locked_fields_json': p.lockedFieldsJson,
        'dirty_fields_json': p.dirtyFieldsJson,
        'created_at': p.createdAt,
        'updated_at': p.updatedAt,
        if (chapters != null) 'chapters': chapters.map(_chToJson).toList(),
      };

  Map<String, dynamic> _chToJson(Chapter c) => {
        'id': c.id ?? 0,
        'project_id': c.projectId,
        'chapter_num': c.chapterNum,
        'title': c.title,
        'outline': c.outline,
        'content': c.content,
        'summary': c.summary,
        'story_day': c.storyDay,
        'story_location': c.storyLocation,
        'content_hash': c.contentHash,
        'word_count': c.wordCount,
        'is_locked': c.isLocked,
        'outline_locked': c.outlineLocked,
        'content_locked': c.contentLocked,
        'dirty_flag': c.dirtyFlag,
        'dirty_reason': c.dirtyReason,
        'dirty_source': c.dirtySource,
        'dirty_updated_at': c.dirtyUpdatedAt,
        'updated_at': c.updatedAt,
      };

  Map<String, dynamic> _ragBookToJson(RagBook b) => {
        'id': b.id ?? 0,
        'title': b.title,
        'author': b.author,
        'file_name': b.fileName,
        'total_chunks': b.totalChunks,
        'total_chars': b.totalChars,
        'deep_analyzed_chunks': b.deepAnalyzedChunks,
        'auto_tagged': b.deepAnalyzedChunks > 0 ? 1 : 0,
        'book_report': b.bookReport,
        'created_at': b.createdAt,
      };

  Map<String, dynamic> _ragChunkToJson(RagChunk c) => {
        'id': c.id ?? 0,
        'book_id': c.bookId,
        'book_title': c.bookTitle,
        'chapter_title': c.chapterTitle,
        'chunk_index': c.chunkIndex,
        'content': c.content,
        'summary': c.summary,
        'tags': c.tags,
        'char_count': c.charCount,
        'dimensions': c.dimensions,
        'score': c.score,
      };

  Future<bool> handle(HttpRequest req, String path, List<String> segs) async {
    if (segs.length < 2) return false;
    final group = segs[1];
    if (group == 'projects') return _handleProjects(req, path, segs);
    if (group == 'rag') return _handleRag(req, path, segs);
    if (group == 'writer') return _handleWriter(req, path, segs);
    return false;
  }

  // ==================== /api/projects/* ====================
  Future<bool> _handleProjects(HttpRequest req, String path, List<String> segs) async {
    final m = req.method;
    final res = req.response;

    if (path == '/api/projects' && m == 'GET') {
      final list = await _db.listProjects();
      await BridgeHttp.sendJson(res, list.map(_projToJson).toList());
      return true;
    }

    if (path == '/api/projects/ai-history' && m == 'GET') {
      final qp = req.uri.queryParameters;
      final kind = (qp['kind'] ?? '').trim();
      final pid = int.tryParse(qp['project_id'] ?? '');
      final cid = int.tryParse(qp['chapter_id'] ?? '');
      final limit = int.tryParse(qp['limit'] ?? '30') ?? 30;
      final items = await _db.listAiHistory(
        kind: kind,
        projectId: pid,
        chapterId: cid,
        limit: limit,
      );
      await BridgeHttp.sendJson(res, {'items': items});
      return true;
    }

    if (path == '/api/projects/ai-history' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final kind = (body['kind'] ?? '').toString().trim();
      if (kind.isEmpty) {
        await BridgeHttp.sendError(res, 400, 'kind 不能为空');
        return true;
      }
      final saved = await _db.saveAiHistory(
        kind: kind,
        content: body['content'] ?? '',
        title: (body['title'] ?? '').toString(),
        projectId: _asInt(body['project_id']) ?? 0,
        chapterId: _asInt(body['chapter_id']) ?? 0,
        meta: body['meta'] is Map ? Map<String, dynamic>.from(body['meta'] as Map) : null,
        recordUid: (body['record_uid'] ?? '').toString(),
      );
      await BridgeHttp.sendJson(res, {'ok': true, 'item': saved});
      return true;
    }

    if (segs.length == 5 && segs[2] == 'ai-history' && segs[4] == 'restore' && m == 'POST') {
      final hid = int.tryParse(segs[3]) ?? 0;
      try {
        final restored = await _guard.restoreSingleSnapshot(hid);
        await BridgeHttp.sendJson(res, restored);
      } on BridgeLockedException catch (e) {
        await BridgeHttp.sendError(res, 423, e.message);
      } catch (e) {
        await BridgeHttp.sendError(res, 400, e.toString().replaceFirst('Invalid argument(s): ', ''));
      }
      return true;
    }

    if (segs.length == 6 && segs[2] == 'guard' && segs[3] == 'batch-snapshots' && segs[5] == 'restore' && m == 'POST') {
      final hid = int.tryParse(segs[4]) ?? 0;
      try {
        final restored = await _guard.restoreBatchSnapshot(hid);
        await BridgeHttp.sendJson(res, restored);
      } on BridgeNotFoundException catch (e) {
        await BridgeHttp.sendError(res, 404, e.message);
      } catch (e) {
        await BridgeHttp.sendError(res, 400, e.toString());
      }
      return true;
    }

    if (segs.length == 4 && segs[2] == 'ai-history' && m == 'DELETE') {
      final hid = int.tryParse(segs[3]) ?? 0;
      final ok = await _db.deleteAiHistory(hid);
      if (!ok) {
        await BridgeHttp.sendError(res, 404, '历史记录不存在');
        return true;
      }
      await BridgeHttp.sendJson(res, {'ok': true});
      return true;
    }

    if (path == '/api/projects' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final now = _store.nowIso();
      final created = await _db.createProject(NovelProject(
        title: (body['title'] ?? '未命名新书').toString(),
        genre: (body['genre'] ?? '玄幻').toString(),
        logline: (body['logline'] ?? '').toString(),
        outlineStyle: (body['outline_style'] ?? 'chronicle').toString(),
        worldBible: (body['world_bible'] ?? '').toString(),
        characterMatrix: (body['character_matrix'] ?? '').toString(),
        totalOutline: (body['total_outline'] ?? '').toString(),
        volumeOutlines: (body['volume_outlines'] ?? '').toString(),
        styleFingerprint: (body['style_fingerprint'] ?? '').toString(),
        createdAt: now,
        updatedAt: now,
      ));
      await BridgeHttp.sendJson(res, _projToJson(created, chapters: const []));
      return true;
    }

    // Gacha endpoints
    if (path == '/api/projects/gacha-history' && m == 'GET') {
      final db = await _store.readyDb();
      final rows = await db.query('gacha_history', orderBy: 'id DESC', limit: 30);
      await BridgeHttp.sendJson(
        res,
        rows
            .map((r) => {
                  'id': r['id'],
                  'genre': r['genre'],
                  'tags': _tryDecodeList(r['tags_json']),
                  'idea': r['idea'],
                  'note': r['note'],
                  'proposals': _tryDecodeList(r['proposals_json']),
                  'created_at': r['created_at'],
                })
            .toList(),
      );
      return true;
    }
    if (segs.length == 4 && segs[2] == 'gacha-history' && m == 'DELETE') {
      final db = await _store.readyDb();
      await db.delete('gacha_history', where: 'id = ?', whereArgs: [int.tryParse(segs[3]) ?? 0]);
      await BridgeHttp.sendJson(res, {'ok': true});
      return true;
    }
    if ((path == '/api/projects/gacha-proposals' || path == '/api/projects/gacha-refine') && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final tags = (body['tags'] as List?)?.map((e) => e.toString()).toList() ?? [];
      final idea = (body['idea'] ?? body['instruction'] ?? '').toString();
      final genre = (body['genre'] ?? '').toString();
      final count = ((body['count'] as num?)?.toInt() ?? 3).clamp(1, 5);
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '你是金牌网文策划。严格输出合法 JSON：{"proposals":[{"title":"书名","genre":"流派","rarity":"SSR/SR/R","hook_tags":["标签"],"logline":"核心梗","goldfinger":"金手指","opening_conflict":"前三章冲突"}]}',
          },
          {
            'role': 'user',
            'content': '请生成 $count 套差异化方案。\n流派：${genre.isEmpty ? '不限' : genre}\n标签：${tags.join('、')}\n补充要求：$idea',
          },
        ],
        tier: 'architect',
        temperature: 0.85,
        scene: path.endsWith('refine') ? 'project.gacha_refine' : 'project.gacha_generate',
        sceneDetail: '${genre.isEmpty ? '不限' : genre} ($count张)',
      );
      final obj = BridgeHttp.extractJsonObject(raw);
      final proposals = (obj['proposals'] as List?) ?? [];
      final db = await _store.readyDb();
      final hid = await db.insert('gacha_history', {
        'genre': genre,
        'tags_json': jsonEncode(tags),
        'idea': idea,
        'note': path.endsWith('refine') ? '定向微调' : '灵感抽卡',
        'proposals_json': jsonEncode(proposals),
        'created_at': _store.nowIso(),
      });
      await BridgeHttp.sendJson(res, {'history_id': hid, 'proposals': proposals});
      return true;
    }

    // Architect chat & commit
    if (path == '/api/projects/architect-chat' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final useWebSearch = body['enable_web_search'] == true;
      final msgs = <Map<String, String>>[
        {
          'role': 'system',
          'content': '你是金牌网文策划编辑，引导作者打磨书名、卖点、世界观、人物网与黄金三章。回复精炼有条理。',
        },
        for (final turn in (body['messages'] as List?) ?? const [])
          if (turn is Map) {'role': (turn['role'] ?? 'user').toString(), 'content': (turn['content'] ?? '').toString()},
      ];
      final reply = await _llm.chatCompletion(
        settings,
        msgs,
        tier: 'architect',
        temperature: 0.75,
        scene: 'project.gacha_consultant',
        sceneDetail: '立项对话',
        enableWebSearch: useWebSearch,
      );
      await BridgeHttp.sendJson(res, {'reply': reply, 'web_search': useWebSearch});
      return true;
    }
    if (path == '/api/projects/architect-commit' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final mode = (body['mode'] ?? 'minimal').toString().trim().toLowerCase() == 'full' ? 'full' : 'minimal';
      final useWebSearch = body['enable_web_search'] == true;
      final outlineStyle = (body['outline_style'] ?? 'chronicle').toString().trim();
      final transcript = ((body['messages'] as List?) ?? const [])
          .whereType<Map>()
          .map((t) => '${t['role'] == 'user' ? '作者' : '策划'}：${t['content']}')
          .join('\n\n');
      final sysPrompt = mode == 'minimal'
          ? '你是资深网文编辑。请把立项讨论提炼为轻量立项卡 JSON（不要提前生成世界观/人物卡/总纲）：{"title":"书名","genre":"流派","logline":"一句话卖点与金手指","constraints_summary":"核心约束、雷区禁忌与关键约定"}'
          : '将立项对话整理为合法 JSON：{"title":"书名","genre":"流派","logline":"卖点","constraints_summary":"核心约束","world_bible":"世界观Markdown","character_matrix":"人物卡Markdown","total_outline":"总纲Markdown"}';
      final raw = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': sysPrompt},
          {'role': 'user', 'content': transcript},
        ],
        tier: 'architect',
        temperature: 0.35,
        scene: 'project.gacha_crystallize',
        sceneDetail: '对话立项',
        enableWebSearch: useWebSearch,
      );
      final data = BridgeHttp.extractJsonObject(raw);
      final now = _store.nowIso();
      final logline = (data['logline'] ?? '').toString().trim();
      final constraintsSummary = (data['constraints_summary'] ?? data['chat_notes'] ?? '').toString().trim();
      final persistedLogline = constraintsSummary.isNotEmpty
          ? (logline.isNotEmpty ? '$logline\n\n【对话约束纪要】\n$constraintsSummary' : '【对话约束纪要】\n$constraintsSummary')
          : logline;
      final created = await _db.createProject(NovelProject(
        title: (data['title'] ?? 'AI对话立项新书').toString(),
        genre: (data['genre'] ?? body['genre'] ?? '玄幻').toString(),
        logline: persistedLogline,
        outlineStyle: outlineStyle.isNotEmpty ? outlineStyle : 'chronicle',
        worldBible: mode == 'minimal' ? '' : (data['world_bible'] ?? '').toString(),
        characterMatrix: mode == 'minimal' ? '' : (data['character_matrix'] ?? '').toString(),
        totalOutline: mode == 'minimal' ? '' : (data['total_outline'] ?? '').toString(),
        createdAt: now,
        updatedAt: now,
      ));
      try {
        await _guard.createBatchSnapshot(
          created.id!,
          label: mode == 'minimal' ? '对话立项初始建库（最小立项卡）' : '对话立项初始建库（全套）',
          trigger: '立项',
        );
      } catch (_) {}
      await BridgeHttp.sendJson(res, {
        'project': _projToJson(created, chapters: const []),
        'mode': mode,
        'web_search': useWebSearch,
        'constraints_summary': constraintsSummary,
      });
      return true;
    }

    // Smart import TXT/MD/EPUB semi-finished novel
    if (path == '/api/projects/smart-import' && m == 'POST') {
      final mp = await BridgeHttp.readMultipart(req);
      final bytes = mp.fileBytes ?? [];
      final fileName = mp.fileName ?? 'novel.txt';
      final text = _storage.extractTextFromFileBytes(fileName, bytes);
      final title = (mp.fields['title'] ?? '').trim().isNotEmpty
          ? mp.fields['title']!.trim()
          : fileName.replaceAll(RegExp(r'\.(txt|md|epub)$', caseSensitive: false), '');
      final genre = (mp.fields['genre'] ?? '玄幻').trim();
      final now = _store.nowIso();
      final created = await _db.createProject(NovelProject(
        title: title,
        genre: genre.isEmpty ? '玄幻' : genre,
        createdAt: now,
        updatedAt: now,
      ));
      final parsedChs = WebnovelEngine.splitIntoChapters(text);
      for (int i = 0; i < parsedChs.length; i++) {
        await _db.createChapter(Chapter(
          projectId: created.id!,
          chapterNum: i + 1,
          title: parsedChs[i].title,
          content: parsedChs[i].body,
          updatedAt: now,
        ));
      }
      final chs = await _db.listChapters(created.id!);
      await BridgeHttp.sendJson(res, {
        'project': _projToJson(created, chapters: chs),
        'chapters_imported': chs.length,
        'ai_reverse_ok': false,
      });
      return true;
    }

    // Per-project routes: /api/projects/:id/...
    if (segs.length >= 3) {
      final pid = int.tryParse(segs[2]) ?? 0;
      final proj = await _db.getProject(pid);
      if (proj == null) {
        await BridgeHttp.sendError(res, 404, '项目不存在');
        return true;
      }

      if (segs.length == 3) {
        if (m == 'GET') {
          final chs = await _db.listChapters(pid);
          await BridgeHttp.sendJson(res, _projToJson(proj, chapters: chs));
          return true;
        }
        if (m == 'PUT') {
          final body = await BridgeHttp.readJsonBody(req);
          final skipPostCheck = body['skip_post_check'] == true;
          final changedAssets = <String>[
            for (final f in BridgeSafetyGuard.assetFields)
              if (body.containsKey(f) && (body[f] ?? '').toString() != _guard.projectAssetValue(proj, f)) f,
          ];
          final blocked = changedAssets.where((f) => _guard.isFieldLocked(proj.lockedFieldsJson, f)).toList();
          if (blocked.isNotEmpty) {
            final names = blocked.map((f) => BridgeSafetyGuard.assetLabels[f] ?? f).join('、');
            await BridgeHttp.sendError(res, 423, '以下资产已定稿锁定，禁止覆盖或修改：$names（请先解锁）');
            return true;
          }
          if (!skipPostCheck) {
            for (final f in changedAssets) {
              final chk = await _guard.runPostCheck(
                pid,
                targetType: 'asset',
                targetKey: f,
                oldText: _guard.projectAssetValue(proj, f),
                newText: (body[f] ?? '').toString(),
              );
              if (chk['ok'] != true) {
                await BridgeHttp.sendError(res, 409, {
                  'message': '「${BridgeSafetyGuard.assetLabels[f] ?? f}」落盘前 POST 自检未通过',
                  'issues': chk['issues'],
                });
                return true;
              }
            }
          }
          final updated = proj.copyWith(
            title: body.containsKey('title') ? (body['title'] ?? '').toString() : null,
            genre: body.containsKey('genre') ? (body['genre'] ?? '').toString() : null,
            logline: body.containsKey('logline') ? (body['logline'] ?? '').toString() : null,
            outlineStyle: body.containsKey('outline_style') ? (body['outline_style'] ?? '').toString() : null,
            worldBible: body.containsKey('world_bible') ? (body['world_bible'] ?? '').toString() : null,
            characterMatrix: body.containsKey('character_matrix') ? (body['character_matrix'] ?? '').toString() : null,
            totalOutline: body.containsKey('total_outline') ? (body['total_outline'] ?? '').toString() : null,
            volumeOutlines: body.containsKey('volume_outlines') ? (body['volume_outlines'] ?? '').toString() : null,
            styleFingerprint: body.containsKey('style_fingerprint') ? (body['style_fingerprint'] ?? '').toString() : null,
            benchmarkReportId: body.containsKey('benchmark_report_id') ? (body['benchmark_report_id'] as num?)?.toInt() : null,
            updatedAt: _store.nowIso(),
          );
          await _db.updateProject(updated);
          for (final f in changedAssets) {
            final newVal = (body[f] ?? '').toString();
            final oldVal = _guard.projectAssetValue(proj, f);
            if (oldVal.trim().isNotEmpty || newVal.trim().isNotEmpty) {
              await _guard.markDownstreamDirty(
                pid,
                sourceType: 'asset',
                sourceKey: f,
                sourceLabel: BridgeSafetyGuard.assetLabels[f] ?? f,
                newText: newVal,
              );
            }
          }
          final latest = await _db.getProject(pid) ?? updated;
          final chs = await _db.listChapters(pid);
          await BridgeHttp.sendJson(res, _projToJson(latest, chapters: chs));
          return true;
        }
        if (m == 'DELETE') {
          await _db.deleteProject(pid);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      final sub = segs.length >= 4 ? segs[3] : '';

      // POST /api/projects/:id/snapshots
      if (sub == 'snapshots' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final kind = (body['kind'] ?? '').toString().trim();
        final content = (body['content'] ?? '').toString();
        if (kind.isEmpty || content.trim().isEmpty) {
          await BridgeHttp.sendError(res, 400, '快照类型或内容为空');
          return true;
        }
        final item = await _db.saveAiHistory(
          kind: kind,
          content: content,
          title: (body['title'] ?? '${body['trigger'] ?? '手存'}快照').toString(),
          projectId: pid,
          chapterId: _asInt(body['chapter_id']) ?? 0,
          meta: {'trigger': (body['trigger'] ?? '手存').toString(), 'char_count': WebnovelEngine.countCleanChars(content)},
          maxPerScope: 28,
        );
        await BridgeHttp.sendJson(res, {'ok': true, 'item': item});
        return true;
      }

      // Guard routes (/api/projects/:id/guard/*)
      if (sub == 'guard') {
        final gsub = segs.length >= 5 ? segs[4] : '';
        try {
          if (gsub == 'status' && m == 'GET') {
            await BridgeHttp.sendJson(res, await _guard.getGuardStatus(pid));
            return true;
          }
          if (gsub == 'lock' && m == 'PUT') {
            final body = await BridgeHttp.readJsonBody(req);
            await BridgeHttp.sendJson(
              res,
              await _guard.setLock(
                pid,
                targetType: (body['target_type'] ?? '').toString(),
                targetId: _asInt(body['target_id']) ?? 0,
                field: (body['field'] ?? '').toString(),
                locked: body['locked'] == true,
                scope: (body['scope'] ?? 'all').toString(),
              ),
            );
            return true;
          }
          if (gsub == 'impact-preview' && m == 'POST') {
            final body = await BridgeHttp.readJsonBody(req);
            await BridgeHttp.sendJson(
              res,
              await _guard.scanImpact(
                pid,
                targetType: (body['target_type'] ?? '').toString(),
                targetKey: (body['target_key'] ?? '').toString(),
                newText: (body['new_text'] ?? '').toString(),
                keywords: ((body['keywords'] as List?) ?? const []).map((e) => e.toString()).toList(),
              ),
            );
            return true;
          }
          if (gsub == 'post-check' && m == 'POST') {
            final body = await BridgeHttp.readJsonBody(req);
            await BridgeHttp.sendJson(
              res,
              await _guard.runPostCheck(
                pid,
                targetType: (body['target_type'] ?? '').toString(),
                targetKey: (body['target_key'] ?? '').toString(),
                oldText: (body['old_text'] ?? '').toString(),
                newText: (body['new_text'] ?? '').toString(),
              ),
            );
            return true;
          }
          if (gsub == 'dirty' && segs.length >= 6 && segs[5] == 'clear' && m == 'POST') {
            final body = await BridgeHttp.readJsonBody(req);
            await BridgeHttp.sendJson(
              res,
              await _guard.clearDirty(
                pid,
                targetType: (body['target_type'] ?? 'all').toString(),
                targetId: _asInt(body['target_id']) ?? 0,
                field: (body['field'] ?? '').toString(),
              ),
            );
            return true;
          }
          if (gsub == 'batch-snapshots') {
            if (m == 'GET') {
              final lim = int.tryParse(req.uri.queryParameters['limit'] ?? '20') ?? 20;
              await BridgeHttp.sendJson(res, {'items': await _guard.listBatchSnapshots(pid, limit: lim)});
              return true;
            }
            if (m == 'POST') {
              final body = await BridgeHttp.readJsonBody(req);
              final cids = (body['chapter_ids'] as List?)?.map((e) => _asInt(e)).whereType<int>().toList();
              final item = await _guard.createBatchSnapshot(
                pid,
                label: (body['label'] ?? '').toString(),
                trigger: (body['trigger'] ?? '手存').toString(),
                chapterIds: cids,
              );
              await BridgeHttp.sendJson(res, {'ok': true, 'item': item});
              return true;
            }
          }
        } on BridgeNotFoundException catch (e) {
          await BridgeHttp.sendError(res, 404, e.message);
          return true;
        } catch (e) {
          await BridgeHttp.sendError(res, 400, e.toString());
          return true;
        }
      }

      // GET /api/projects/:id/search (zero-token cross-project SQLite search)
      if (sub == 'search' && m == 'GET') {
        final q = (req.uri.queryParameters['q'] ?? '').trim();
        final lim = (int.tryParse(req.uri.queryParameters['limit'] ?? '40') ?? 40).clamp(1, 100);
        if (q.isEmpty) {
          await BridgeHttp.sendJson(res, {'query': '', 'total': 0, 'items': const []});
          return true;
        }
        final hits = await _db.searchAcrossProject(query: q, projectId: pid, limit: lim);
        final items = hits.map((h) {
          final scope = (h['scope'] ?? '').toString();
          return {
            'source_type': scope == 'chapter' ? 'chapter_content' : scope,
            'source_key': (h['targetTab'] ?? '').toString(),
            'id': (h['snapshotId'] ?? h['chapterId'] ?? h['projectId'] ?? 0),
            'chapter_id': h['chapterId'],
            'chapter_num': h['chapterNum'],
            'title': (h['title'] ?? '').toString(),
            'match_count': 1,
            'snippet': (h['snippet'] ?? '').toString(),
            'updated_at': '',
          };
        }).toList();
        await BridgeHttp.sendJson(res, {'query': q, 'total': items.length, 'items': items});
        return true;
      }

      // Character Graph API (/api/projects/:id/character-graph*)
      if (sub == 'character-graph') {
        try {
          if (segs.length == 4 && m == 'GET') {
            final chNum = int.tryParse(req.uri.queryParameters['chapter_num'] ?? '9999') ?? 9999;
            await BridgeHttp.sendJson(res, await _guard.buildCharacterGraph(pid, chapterNum: chNum));
            return true;
          }
          if (segs.length == 5 && segs[4] == 'edges' && m == 'POST') {
            final body = await BridgeHttp.readJsonBody(req);
            await BridgeHttp.sendJson(
              res,
              await _guard.upsertCharacterEdgeByName(
                pid,
                sourceName: (body['source_name'] ?? '').toString(),
                targetName: (body['target_name'] ?? '').toString(),
                relationType: (body['relation_type'] ?? '').toString(),
                description: (body['description'] ?? '').toString(),
                effectiveChapter: _asInt(body['effective_chapter']) ?? 0,
                relationId: _asInt(body['relation_id']),
              ),
            );
            return true;
          }
          if (segs.length == 6 && segs[4] == 'edges' && segs[5] == 'hide' && m == 'POST') {
            final body = await BridgeHttp.readJsonBody(req);
            await BridgeHttp.sendJson(res, await _guard.hideParsedEdge(pid, (body['edge_key'] ?? '').toString()));
            return true;
          }
        } catch (e) {
          await BridgeHttp.sendError(res, 400, e.toString());
          return true;
        }
      }

      // POST /export
      if (sub == 'export' && m == 'POST') {
        final s = await _db.getSettings();
        final chs = await _db.listChapters(pid);
        final pathOut = await _storage.exportProjectBundle(
          project: proj,
          chapters: chs,
          customDirPath: s.storageDirPath,
          includeEpub: true,
        );
        await BridgeHttp.sendJson(res, {'ok': true, 'path': pathOut});
        return true;
      }

      // POST /upload-object-storage
      if (sub == 'upload-object-storage' && m == 'POST') {
        final s = await _db.getSettings();
        await _obj.pushWorkspaceToCloud(s, _db);
        await BridgeHttp.sendJson(res, {
          'ok': true,
          'epub': {'url': 'sync/moshu_cloud_sync.json'},
          'backup': {'url': 'sync/moshu_cloud_sync.json'},
        });
        return true;
      }

      // GET /api/projects/:id/export-epub
      if (sub == 'export-epub' && m == 'GET') {
        final chs = await _db.listChapters(pid);
        final epubBytes = _storage.buildEpubBytes(proj, chs);
        final safeTitle = proj.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim().isEmpty
            ? 'project_$pid'
            : proj.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
        final encoded = Uri.encodeComponent('$safeTitle.epub');
        res.statusCode = 200;
        res.headers.contentType = ContentType('application', 'epub+zip');
        res.headers.set('Content-Disposition', "attachment; filename*=UTF-8''$encoded");
        res.add(epubBytes);
        await res.close();
        return true;
      }

      // POST /api/projects/:id/golden-3-diagnostic
      if (sub == 'golden-3-diagnostic' && m == 'POST') {
        final chs = (await _db.listChapters(pid)).where((c) => c.chapterNum <= 3).toList();
        final combined = chs.map((c) => c.content.trim()).where((s) => s.isNotEmpty).join('\n\n');
        final cleanLen = WebnovelEngine.countCleanChars(combined);
        if (cleanLen < 200) {
          await BridgeHttp.sendError(res, 400, '前 3 章正文不足 200 字，无法执行黄金三章诊断');
          return true;
        }
        final metrics = WebnovelEngine.runDeAiCheck(combined);
        final settings = await _db.getSettings();
        final preview300 = combined.length > 300 ? combined.substring(0, 300) : combined;
        final excerpt = combined.length > 5500 ? combined.substring(0, 5500) : combined;
        final report = await _runTrackedTask(
          taskType: 'golden_3',
          title: '黄金三章诊断：《${proj.title}》',
          detail: '正在对标起点/番茄留存标准诊断前 3 章...',
          doneDetail: '黄金三章诊断已完成并存档',
          body: () => _llm.chatCompletion(
            settings,
            [
              {
                'role': 'system',
                'content': '你是起点金牌编辑星河风格的资深男频主编，专精【1.7秒定律 + 代入感四要素 + 做减法 + 黄金三章一万字决高下】商业诊断。严禁讨好夸奖！',
              },
              {
                'role': 'user',
                'content':
                    '请对《${proj.title}》（${proj.genre}）的前三章做手术级商业诊断：\n'
                    '当前总字数 $cleanLen 字，对话占比 ${(metrics.dialogueRatio * 100).round()}%（标杆均值 32%），平均句长 ${metrics.avgSentenceLen} 字（标杆均值 19.0 字）。\n\n'
                    '【前 300 字（手机第一屏 / 1.7 秒钩子检验）】：\n$preview300\n\n'
                    '请严格按以下 5 项输出诊断手术单：\n'
                    '1. 【1.7秒第一屏生死线】\n2. 【代入感四要素核验】\n3. 【金手指与 S 级关系改变】\n4. 【做减法砍废戏清单】\n5. 【具体修改手术单（3 条可直接落刀）】\n\n'
                    '前三章正文：\n$excerpt',
              },
            ],
            tier: 'architect',
            temperature: 0.4,
            scene: 'project.golden_3_diagnostic',
            sceneDetail: '《${proj.title}》',
          ),
        );
        final g3Obj = {
          'metrics': {
            'total_chars': cleanLen,
            'dialogue_ratio': metrics.dialogueRatio,
            'avg_sentence_len': metrics.avgSentenceLen,
            'action_density': 0.0,
            'rag_benchmark_dialogue': 0.32,
            'rag_benchmark_sentence_len': 19.0,
          },
          'report': report.trim(),
        };
        try {
          await _db.saveAiHistory(
            kind: 'golden_3',
            content: g3Obj,
            title: '黄金三章诊断 · 《${proj.title}》($cleanLen字)',
            projectId: pid,
          );
        } catch (_) {}
        await BridgeHttp.sendJson(res, g3Obj);
        return true;
      }

      // POST /api/projects/:id/generate-packaging
      if (sub == 'generate-packaging' && m == 'POST') {
        final settings = await _db.getSettings();
        final wb = proj.worldBible.length > 1200 ? proj.worldBible.substring(0, 1200) : proj.worldBible;
        final result = await _runTrackedTask(
          taskType: 'packaging',
          title: '商业书名简介包装：《${proj.title}》',
          detail: '正在生成 5 个直白吸睛书名与 3 版商业简介...',
          doneDetail: '商业包装方案已生成并存档',
          body: () => _llm.chatCompletion(
            settings,
            [
              {'role': 'system', 'content': '你是起点金牌编辑星河风格的商业包装顾问，奉行「新人卖的是商品，大神卖的是作品」。'},
              {
                'role': 'user',
                'content':
                    '请为小说《${proj.title}》（题材：${proj.genre}）生成【商业包装三件套】：\n'
                    '核心梗：${proj.logline.isNotEmpty ? proj.logline : '暂无'}\n'
                    '世界观摘要：$wb\n\n'
                    '请严格输出：\n'
                    '## 1. 5 个直白吸睛书名（直白点明卖点与金手指，严禁谜语人）\n'
                    '## 2. 3 版商业简介（主角处境 + 金手指 + 核心期待感）\n'
                    '## 3. 2026 S 级题材校验（是否改变人与人之间的关系，并给 2 条强化人际冲突微调建议）',
              },
            ],
            tier: 'architect',
            temperature: 0.75,
            scene: 'project.generate_packaging',
            sceneDetail: '《${proj.title}》',
          ),
        );
        final cleanPkg = result.trim();
        try {
          await _db.saveAiHistory(
            kind: 'packaging',
            content: cleanPkg,
            title: '书名简介包装 · 《${proj.title}》',
            projectId: pid,
          );
        } catch (_) {}
        await BridgeHttp.sendJson(res, {'packaging': cleanPkg});
        return true;
      }

      // SSE asset generation / revision / audit / style extract / chapter outline
      if ((sub == 'generate-asset' ||
              sub == 'revise-asset' ||
              sub == 'audit-world' ||
              sub == 'extract-style' ||
              sub == 'generate-chapter-outline') &&
          m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        if (sub == 'extract-style' && _guard.isFieldLocked(proj.lockedFieldsJson, 'style_fingerprint')) {
          await BridgeHttp.sendError(res, 423, '「文风指纹与禁忌」已定稿锁定，禁止 AI 覆盖重写（请先解锁）');
          return true;
        }
        String? requestedAssetField;
        if (sub == 'generate-asset' || sub == 'revise-asset') {
          requestedAssetField = (body['asset_type'] ?? 'world_bible').toString();
          if (_guard.isFieldLocked(proj.lockedFieldsJson, requestedAssetField)) {
            final label = BridgeSafetyGuard.assetLabels[requestedAssetField] ?? requestedAssetField;
            await BridgeHttp.sendError(res, 423, '「$label」已定稿锁定，禁止 AI 覆盖重写（请先解锁）');
            return true;
          }
        }
        final useWebSearch = body['enable_web_search'] == true;
        final charMode = (sub == 'generate-asset' && requestedAssetField == 'character_matrix')
            ? (body['char_mode'] ?? 'full_replace').toString().trim()
            : '';
        final appendMode = sub == 'generate-asset' &&
            body['append_mode'] == true &&
            const ['world_bible', 'total_outline', 'volume_outlines'].contains(requestedAssetField);
        final settings = await _db.getSettings();
        BridgeHttp.prepareSse(res);
        try {
          List<Map<String, String>> msgs;
          String? saveField;
          String? styleTarget;
          if (sub == 'extract-style') {
            styleTarget = (body['scene_type'] ?? 'all').toString();
            msgs = WebnovelEngine.buildStyleExtractMessages((body['samples'] ?? '').toString(), sceneType: styleTarget);
          } else if (sub == 'audit-world') {
            msgs = [
              {'role': 'system', 'content': '你是毒舌起点主编，请对以下世界观与人物设定进行逻辑自洽性排雷审计，指出矛盾与可改进之处。'},
              {'role': 'user', 'content': '书名：《${proj.title}》\n世界观：${proj.worldBible}\n人物：${proj.characterMatrix}\n总纲：${proj.totalOutline}\n重点：${body['extra_focus'] ?? ''}'},
            ];
          } else if (sub == 'generate-chapter-outline') {
            final cnum = (body['chapter_num'] as num?)?.toInt() ?? 1;
            final ledgerText = (body['ledger_text'] ?? '').toString().trim();
            final ledgerBlock = ledgerText.isEmpty
                ? ''
                : '\n【主角数值与资产硬账本】\n${ledgerText.length > 700 ? ledgerText.substring(0, 700) : ledgerText}\n（严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词）';
            msgs = [
              {'role': 'system', 'content': '你是白金网文责编，请为指定章节撰写节奏紧凑、有明确看点或冲突与章末钩子的细纲，贴合题材调性，杜绝强行套用打脸模板。'},
              {'role': 'user', 'content': '书名：《${proj.title}》（${proj.genre}）\n总纲：${proj.totalOutline}$ledgerBlock\n请写第$cnum章「${body['title_hint'] ?? ''}」细纲。补充：${body['extra_instruction'] ?? ''}'},
            ];
          } else {
            saveField = requestedAssetField ?? 'world_bible';
            final cur = (body['current_content'] ?? '').toString();
            final inst = (body['instruction'] ?? body['extra_instruction'] ?? '').toString();
            var modeGuide = '';
            if (sub == 'generate-asset') {
              if (saveField == 'character_matrix' && charMode == 'expand_new') {
                final chs = await _db.listChapters(pid);
                final chSum = chs
                    .where((c) => c.outline.trim().isNotEmpty || c.content.trim().isNotEmpty)
                    .take(30)
                    .map((c) => '第${c.chapterNum}章《${c.title}》：${c.outline.trim().isNotEmpty ? c.outline.trim() : c.content.trim().substring(0, c.content.trim().length > 120 ? 120 : c.content.trim().length)}')
                    .join('\n');
                final existingBrief = proj.characterMatrix.length > 2600 ? proj.characterMatrix.substring(0, 2600) : proj.characterMatrix;
                modeGuide = '\n【增量扩展新人物模式】以下为已有核心角色设定（禁止复述或改名推翻已有角色）：\n$existingBrief\n'
                    '${chSum.isEmpty ? '' : '\n【近期章节进展参考】\n$chSum\n'}'
                    '请仅补充本阶段新登场角色/势力人物，不要重写已有角色，文末可附「## 2.5 核心人物关系边清单」。';
              } else if (saveField == 'character_matrix' && charMode == 'lock_existing' && proj.characterMatrix.trim().isNotEmpty) {
                final existingBrief = proj.characterMatrix.length > 2600 ? proj.characterMatrix.substring(0, 2600) : proj.characterMatrix;
                modeGuide = '\n【锁定现有主要人物姓名与核心设定模式】保留以下既有角色的姓名、身份、等级与核心性格不改：\n$existingBrief\n在其基础上补全细节、关系张力或补充次要配角。';
              } else if (appendMode && _guard.projectAssetValue(proj, saveField).trim().isNotEmpty) {
                final chs = await _db.listChapters(pid);
                final chSum = chs
                    .where((c) => c.outline.trim().isNotEmpty || c.content.trim().isNotEmpty)
                    .take(30)
                    .map((c) => '第${c.chapterNum}章《${c.title}》：${c.outline.trim().isNotEmpty ? c.outline.trim() : c.content.trim().substring(0, c.content.trim().length > 120 ? 120 : c.content.trim().length)}')
                    .join('\n');
                final prevRaw = _guard.projectAssetValue(proj, saveField).trim();
                final prevTail = prevRaw.length > 2400 ? prevRaw.substring(prevRaw.length - 2400) : prevRaw;
                modeGuide = '\n【增量续写模式】请紧接以下既有内容末尾继续扩写新内容/新分卷（禁止重复前文已有章节或推翻前序设定）：\n$prevTail\n'
                    '${chSum.isEmpty ? '' : '\n【已写章节进展】\n$chSum\n'}';
              }
            }
            msgs = [
              {'role': 'system', 'content': '你是顶级商业网文架构师，请用结构化 Markdown 输出高质量设定文档。'},
              {
                'role': 'user',
                'content': sub == 'revise-asset'
                    ? '书名：《${proj.title}》\n请按意见修改 $saveField：\n修改意见：$inst\n\n当前内容：\n$cur'
                    : '书名：《${proj.title}》（${proj.genre}）\n卖点：${proj.logline}\n请撰写「$saveField」。${saveField == 'character_matrix' ? '人物设定仅写性格、决策逻辑、核心动机与自然语气/说话节奏；一般人物与主角严禁设定习惯性小动作/手部动作或口头禅/口癖（仅极少数特点极鲜明的负面/怪癖角色可克制设置一个，忌每次复读）。并在文末单列「## 2.5 核心人物关系边清单」，每行按「A → B｜关系类型（敌对/盟友/利益/暗线）｜简短说明」列出关键人物关系（说明2~8字）。' : ''}$modeGuide\n补充要求：$inst',
              },
            ];
          }

          final streamScene = switch (sub) {
            'extract-style' => 'project.extract_style',
            'audit-world' => 'project.audit_world',
            'generate-chapter-outline' => 'project.generate_chapter_outline',
            'revise-asset' => 'project.revise_asset',
            _ => switch (saveField) {
                'world_bible' => 'project.generate_world_bible',
                'character_matrix' => 'project.generate_characters',
                'total_outline' => 'project.generate_total_outline',
                'volume_outlines' => 'project.generate_volume_outlines',
                _ => 'project.generate_asset',
              },
          };
          final full = await _runTrackedTask(
            taskType: sub == 'audit-world' ? 'world_audit' : (styleTarget != null ? 'extract_style' : 'project_asset'),
            title: sub == 'audit-world'
                ? '编辑排雷(10问)：《${proj.title}》'
                : '生成${saveField ?? styleTarget ?? sub}：《${proj.title}》',
            detail: '正在流式生成中...',
            doneDetail: '生成已完成并存档',
            body: () async {
              final buf = StringBuffer();
              await for (final tok in _llm.streamChatCompletion(
                settings,
                msgs,
                tier: 'architect',
                temperature: 0.65,
                scene: streamScene,
                sceneDetail: '《${proj.title}》${saveField ?? styleTarget ?? sub}',
                enableWebSearch: useWebSearch,
              )) {
                buf.write(tok);
                await BridgeHttp.sendSseEvent(res, {'type': 'token', 'content': tok});
              }
              return buf.toString();
            },
          );
          var finalContent = full;
          if (sub == 'audit-world' && full.trim().isNotEmpty) {
            try {
              await _db.saveAiHistory(
                kind: 'world_audit',
                content: full.trim(),
                title: '排雷10问 · 《${proj.title}》',
                projectId: pid,
              );
            } catch (_) {}
          } else if (saveField != null) {
            final prevFieldVal = _guard.projectAssetValue(proj, saveField).trim();
            final genTrim = full.trim();
            final now = _store.nowIso();
            final stamp = now.substring(0, 16).replaceFirst('T', ' ');
            if (sub == 'generate-asset' &&
                saveField == 'character_matrix' &&
                charMode == 'expand_new' &&
                prevFieldVal.isNotEmpty &&
                genTrim.isNotEmpty) {
              finalContent = '$prevFieldVal\n\n## 增量扩展新人物（$stamp）\n\n$genTrim';
            } else if (appendMode && prevFieldVal.isNotEmpty && genTrim.isNotEmpty) {
              final heading = switch (saveField) {
                'world_bible' => '增量补充新设定',
                'total_outline' => '续写后续卷',
                'volume_outlines' => '续写下一卷故事卡',
                _ => '增量续写',
              };
              finalContent = '$prevFieldVal\n\n## $heading（$stamp）\n\n$genTrim';
            }
            if (prevFieldVal.isNotEmpty && prevFieldVal != finalContent.trim()) {
              try {
                await _db.saveAiHistory(
                  kind: 'asset_snapshot:$saveField',
                  content: prevFieldVal,
                  title: '覆盖前备份 · $saveField',
                  projectId: pid,
                );
              } catch (_) {}
            }
            await _db.updateProject(_guard.withProjectAssetValue(proj, saveField, finalContent, now));
            if (prevFieldVal != finalContent.trim()) {
              await _guard.markDownstreamDirty(
                pid,
                sourceType: 'asset',
                sourceKey: saveField,
                sourceLabel: BridgeSafetyGuard.assetLabels[saveField] ?? saveField,
                newText: finalContent,
              );
            }
            if (sub == 'generate-asset') {
              await _guard.clearDirty(pid, targetType: 'asset', field: saveField);
            }
          } else if (styleTarget != null) {
            final prevStyle = proj.styleFingerprint.trim();
            if (prevStyle.isNotEmpty) {
              try {
                await _db.saveAiHistory(
                  kind: 'asset_snapshot:style_fingerprint',
                  content: proj.styleFingerprint,
                  title: '覆盖前备份 · 文风指纹 ($styleTarget)',
                  projectId: pid,
                );
              } catch (_) {}
            }
            final scenes = WebnovelEngine.parseStyleFingerprint(proj.styleFingerprint);
            if (styleTarget == 'all') {
              scenes.addAll(WebnovelEngine.parseMultiSceneExtraction(full));
            } else {
              scenes[styleTarget] = full;
            }
            final serialized = WebnovelEngine.serializeStyleFingerprint(scenes);
            await _db.updateProject(proj.copyWith(
              styleFingerprint: serialized,
              updatedAt: _store.nowIso(),
            ));
            if (prevStyle != serialized.trim()) {
              await _guard.markDownstreamDirty(
                pid,
                sourceType: 'asset',
                sourceKey: 'style_fingerprint',
                sourceLabel: '文风指纹与禁忌',
                newText: serialized,
              );
            }
            await _guard.clearDirty(pid, targetType: 'asset', field: 'style_fingerprint');
            finalContent = full;
          }
          await BridgeHttp.sendSseEvent(res, {'type': 'done', 'content': finalContent});
        } catch (e) {
          await BridgeHttp.sendSseEvent(res, {'type': 'error', 'detail': e.toString().replaceFirst('Exception: ', '')});
        }
        await res.close();
        return true;
      }

      // POST /refine-asset
      if (sub == 'refine-asset' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final field = (body['field'] ?? 'world_bible').toString();
        if (_guard.isFieldLocked(proj.lockedFieldsJson, field)) {
          final label = BridgeSafetyGuard.assetLabels[field] ?? field;
          await BridgeHttp.sendError(res, 423, '「$label」已定稿锁定，禁止微调覆盖（请先解锁）');
          return true;
        }
        final cur = (body['current_content'] ?? '').toString();
        final inst = (body['instruction'] ?? '').toString();
        final useWebSearch = body['enable_web_search'] == true;
        final settings = await _db.getSettings();
        final out = await _runTrackedTask(
          taskType: 'refine_asset',
          title: '微调设定：《${proj.title}》($field)',
          detail: '正在按指令定向微调设定...',
          doneDetail: '设定微调完成并已备份旧版',
          body: () => _llm.chatCompletion(
            settings,
            [
              {'role': 'system', 'content': '你是商业网文架构师，请按指令改写以下设定文档并直接输出修改后的全文。'},
              {'role': 'user', 'content': '指令：$inst\n\n原文：\n$cur'},
            ],
            tier: 'architect',
            temperature: 0.5,
            scene: 'project.refine_asset',
            sceneDetail: '《${proj.title}》$field',
            enableWebSearch: useWebSearch,
          ),
        );
        final cleaned = ThinkTagStreamFilter.stripAll(out).trim();
        final now = _store.nowIso();
        if (cur.trim().isNotEmpty && cur.trim() != cleaned && const ['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].contains(field)) {
          try {
            await _db.saveAiHistory(
              kind: 'asset_snapshot:$field',
              content: cur.trim(),
              title: '微调前备份 · $field',
              projectId: pid,
            );
          } catch (_) {}
        }
        final updatedProj = switch (field) {
          'world_bible' => proj.copyWith(worldBible: cleaned, updatedAt: now),
          'character_matrix' => proj.copyWith(characterMatrix: cleaned, updatedAt: now),
          'total_outline' => proj.copyWith(totalOutline: cleaned, updatedAt: now),
          'volume_outlines' => proj.copyWith(volumeOutlines: cleaned, updatedAt: now),
          'logline' => proj.copyWith(logline: cleaned, updatedAt: now),
          _ => null,
        };
        if (updatedProj != null) {
          await _db.updateProject(updatedProj);
          if (cur.trim() != cleaned && const ['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].contains(field)) {
            await _guard.markDownstreamDirty(
              pid,
              sourceType: 'asset',
              sourceKey: field,
              sourceLabel: BridgeSafetyGuard.assetLabels[field] ?? field,
              newText: cleaned,
            );
          }
        }
        await BridgeHttp.sendJson(res, {'ok': true, 'field': field, 'content': cleaned, 'updated_at': now});
        return true;
      }

      // Chapters sub-routes
      if (sub == 'chapters') {
        if (segs.length == 4 && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final created = await _db.createChapter(Chapter(
            projectId: pid,
            chapterNum: (body['chapter_num'] as num?)?.toInt() ?? 1,
            title: (body['title'] ?? '新章节').toString(),
            outline: (body['outline'] ?? '').toString(),
            content: (body['content'] ?? '').toString(),
            storyDay: (body['story_day'] ?? '').toString(),
            storyLocation: (body['story_location'] ?? '').toString(),
            updatedAt: _store.nowIso(),
          ));
          await BridgeHttp.sendJson(res, _chToJson(created));
          return true;
        }
        if (segs.length == 5 && segs[4] == 'batch-outlines' && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final start = (body['start_chapter'] as num?)?.toInt() ?? 1;
          final count = ((body['count'] as num?)?.toInt() ?? 3).clamp(1, 10);
          final settings = await _db.getSettings();
          final track = WebnovelEngine.resolveGenreTrack(proj.genre);
          final ledgerText = (body['ledger_text'] ?? '').toString().trim();
          final ledgerBlock = ledgerText.isEmpty
              ? ''
              : '\n【主角硬账本】\n${ledgerText.length > 700 ? ledgerText.substring(0, 700) : ledgerText}\n（严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词）';
          final raw = await _llm.chatCompletion(
            settings,
            [
              {
                'role': 'system',
                'content':
                    '你是起点白金级连载总编剧。请为作者连续规划紧凑单元章纲序列，控制波峰波谷节奏（每 2~3 章必有实质收获、奇观兑现或交锋爆发；默认 2,000~3,000 字/章、每章 2~3 个核心场景/节拍；只写态度转折与信息意图，禁硬预设装酷口号短台词与口头禅，涉设局栽赃须标反常破绽/信息差线索），杜绝水文与章章硬套打脸模板。\n严格输出合法 JSON：{"arc_theme":"本单元核心看点与情绪曲线","chapters":[{"chapter_num":1,"title":"章名","pacing_role":"立危铺垫|脑洞发育|奇观探索|群像日常|冲突交锋|收获变现|大高潮爆发|悬念转折","tension_score":7,"outline":"完整单章章纲(含章节类型、核心目标、信息差边界、下幕变现物品与3~4个完整大场次节点)"}]}',
              },
              {
                'role': 'user',
                'content':
                    '书名：《${proj.title}》（${proj.genre}｜赛道：${track['label']}）\n赛道策划指引：${(track['outline_hint'] ?? track['craft_rule'] ?? '').toString()}\n总纲：${proj.totalOutline}$ledgerBlock\n请连续规划第 $start 至 ${start + count - 1} 章（共 $count 章）连贯章纲：张力分(1-10)需呈波峰波谷起伏（如 5->6->8->6->9），相邻章钩子自然衔接，每章 3~4 个完整大场次节点。补充：${body['extra_instruction'] ?? ''}',
              },
            ],
            tier: 'architect',
            temperature: 0.6,
            scene: 'project.batch_chapter_outlines',
            sceneDetail: '第$start章起共$count章',
          );
          final obj = BridgeHttp.extractJsonObject(raw);
          final list = (obj['chapters'] as List?) ?? [];
          final autoCreate = body['auto_create_chapters'] == true;
          final overwriteExisting = body['overwrite_existing'] == true;
          final existingChs = await _db.listChapters(pid);
          final byNum = <int, Chapter>{for (final c in existingChs) c.chapterNum: c};
          final rawDb = await _store.readyDb();
          final lockById = <int, bool>{};
          try {
            final rows = await rawDb.rawQuery('SELECT id, is_locked, outline_locked FROM chapters WHERE project_id = ?', [pid]);
            for (final r in rows) {
              final rid = (r['id'] as num?)?.toInt() ?? 0;
              final locked = ((r['is_locked'] as num?)?.toInt() ?? 0) != 0 || ((r['outline_locked'] as num?)?.toInt() ?? 0) != 0;
              lockById[rid] = locked;
            }
          } catch (_) {
            // Mobile schema may not yet include lock columns; treat as unlocked.
          }
          final createdChapters = <int>[];
          final updatedChapters = <int>[];
          final skippedLocked = <int>[];
          final skippedExisting = <int>[];
          final outChs = <Map<String, dynamic>>[];
          for (int i = 0; i < list.length; i++) {
            final item = list[i];
            if (item is! Map) continue;
            final cnum = _asInt(item['chapter_num']) ?? (start + i);
            final ctitle = (item['title'] ?? '第$cnum章').toString();
            final cout = (item['outline'] ?? '').toString();
            int cid = 0;
            if (autoCreate) {
              final existing = byNum[cnum];
              if (existing != null && existing.id != null) {
                cid = existing.id!;
                final isLocked = lockById[cid] == true;
                final hasOutline = existing.outline.trim().isNotEmpty;
                if (isLocked) {
                  skippedLocked.add(cnum);
                } else if (hasOutline && !overwriteExisting) {
                  skippedExisting.add(cnum);
                } else {
                  final updated = existing.copyWith(
                    title: existing.title.trim().isEmpty ? ctitle : existing.title,
                    outline: cout,
                    updatedAt: _store.nowIso(),
                  );
                  await _db.updateChapter(updated);
                  byNum[cnum] = updated;
                  updatedChapters.add(cnum);
                }
              } else {
                final created = await _db.createChapter(Chapter(
                  projectId: pid,
                  chapterNum: cnum,
                  title: ctitle,
                  outline: cout,
                  updatedAt: _store.nowIso(),
                ));
                cid = created.id ?? 0;
                byNum[cnum] = created;
                createdChapters.add(cnum);
              }
            }
            outChs.add({
              'id': cid,
              'chapter_num': cnum,
              'title': ctitle,
              'pacing_role': (item['pacing_role'] ?? '推进').toString(),
              'tension_score': _asInt(item['tension_score']) ?? 6,
              'outline': cout,
            });
          }
          await BridgeHttp.sendJson(res, {
            'arc_theme': (obj['arc_theme'] ?? '阶段剧情').toString(),
            'count': outChs.length,
            'chapters': outChs,
            'created_chapters': createdChapters,
            'updated_chapters': updatedChapters,
            'skipped_locked': skippedLocked,
            'skipped_existing': skippedExisting,
          });
          return true;
        }
        if (segs.length == 5 && segs[4] == 'clear-unlocked-outlines' && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final deleteEmpty = body['delete_empty_chapters'] == true;
          final rawIds = (body['chapter_ids'] as List?) ?? const [];
          final targetIds = rawIds.map((e) => int.tryParse('$e') ?? 0).where((e) => e > 0).toSet();
          final rawNums = (body['chapter_numbers'] as List?) ?? const [];
          final targetNums = rawNums.map((e) => int.tryParse('$e') ?? 0).where((e) => e > 0).toSet();
          final chs = await _db.listChapters(pid);
          final lockById = <int, bool>{};
          try {
            final rawDb = await _store.readyDb();
            final lr = await rawDb.rawQuery('SELECT id, is_locked, outline_locked, content_locked FROM chapters WHERE project_id = ?', [pid]);
            for (final r in lr) {
              final id = (r['id'] as num?)?.toInt() ?? 0;
              lockById[id] = ((r['is_locked'] as num?)?.toInt() ?? 0) != 0 || ((r['outline_locked'] as num?)?.toInt() ?? 0) != 0 || ((r['content_locked'] as num?)?.toInt() ?? 0) != 0;
            }
          } catch (_) {
            // Mobile schema may not yet include lock columns.
          }
          final clearedChapters = <int>[];
          final deletedChapters = <int>[];
          final skippedLocked = <int>[];
          final skippedHasContent = <int>[];
          for (final ch in chs) {
            final inScope = (targetIds.isEmpty && targetNums.isEmpty) || targetIds.contains(ch.id) || targetNums.contains(ch.chapterNum);
            if (!inScope) continue;
            if (lockById[ch.id] == true) {
              skippedLocked.add(ch.chapterNum);
              continue;
            }
            if (ch.content.trim().isNotEmpty) {
              skippedHasContent.add(ch.chapterNum);
              continue;
            }
            if (deleteEmpty) {
              if (ch.id != null) await _db.deleteChapter(ch.id!);
              deletedChapters.add(ch.chapterNum);
            } else if (ch.outline.trim().isNotEmpty) {
              await _db.updateChapter(ch.copyWith(outline: '', updatedAt: _store.nowIso()));
              clearedChapters.add(ch.chapterNum);
            }
          }
          await BridgeHttp.sendJson(res, {
            'ok': true,
            'mode': deleteEmpty ? 'delete_empty_chapters' : 'clear_outlines',
            'cleared_count': clearedChapters.length,
            'cleared_chapters': clearedChapters,
            'deleted_count': deletedChapters.length,
            'deleted_chapters': deletedChapters,
            'skipped_locked': skippedLocked,
            'skipped_has_content': skippedHasContent,
          });
          return true;
        }
        if (segs.length == 5 && segs[4] == 'meta' && m == 'GET') {
          final limit = int.tryParse(req.uri.queryParameters['limit'] ?? '0') ?? 0;
          final offset = int.tryParse(req.uri.queryParameters['offset'] ?? '0') ?? 0;
          var list = await _db.listChapters(pid);
          if (offset > 0) list = offset >= list.length ? const [] : list.sublist(offset);
          if (limit > 0 && list.length > limit) list = list.sublist(0, limit);
          final meta = list.map((c) => ({
            'id': c.id ?? 0,
            'project_id': c.projectId,
            'chapter_num': c.chapterNum,
            'title': c.title,
            'word_count': c.wordCount,
            'status': 'draft',
            'is_locked': c.isLocked,
            'outline_locked': c.outlineLocked,
            'updated_at': c.updatedAt,
            'has_content': c.content.trim().isNotEmpty,
            'has_outline': c.outline.trim().isNotEmpty,
            'has_summary': c.summary.trim().isNotEmpty,
            'content_len': c.content.length,
            'outline_len': c.outline.length,
            'summary_len': c.summary.length,
          })).toList();
          await BridgeHttp.sendJson(res, meta);
          return true;
        }
        if (segs.length >= 5) {
          final cid = int.tryParse(segs[4]) ?? 0;
          final chs = await _db.listChapters(pid);
          final ch = chs.where((c) => c.id == cid).firstOrNull;
          if (ch == null) {
            await BridgeHttp.sendError(res, 404, '章节不存在');
            return true;
          }
          if (segs.length == 6 && segs[5] == 'elements' && m == 'GET') {
            try {
              await BridgeHttp.sendJson(res, await _guard.analyzeChapterElements(pid, cid));
            } on BridgeNotFoundException catch (e) {
              await BridgeHttp.sendError(res, 404, e.message);
            }
            return true;
          }
          if (segs.length == 5) {
            if (m == 'GET') {
              await BridgeHttp.sendJson(res, _chToJson(ch));
              return true;
            }
            if (m == 'PUT') {
              final body = await BridgeHttp.readJsonBody(req);
              final changedFields = <String>[
                if (body.containsKey('title') && (body['title'] ?? '').toString() != ch.title) 'title',
                if (body.containsKey('outline') && (body['outline'] ?? '').toString() != ch.outline) 'outline',
                if (body.containsKey('content') && (body['content'] ?? '').toString() != ch.content) 'content',
                if (body.containsKey('chapter_num') && (_asInt(body['chapter_num']) ?? ch.chapterNum) != ch.chapterNum) 'chapter_num',
              ];
              final lockErr = _guard.checkChapterLockReason(ch, changedFields);
              if (lockErr != null) {
                await BridgeHttp.sendError(res, 423, lockErr);
                return true;
              }
              if (body['skip_post_check'] != true) {
                if (changedFields.contains('content')) {
                  final chk = await _guard.runPostCheck(
                    pid,
                    targetType: 'chapter_content',
                    targetKey: '${ch.chapterNum}',
                    oldText: ch.content,
                    newText: (body['content'] ?? '').toString(),
                  );
                  if (chk['ok'] != true) {
                    await BridgeHttp.sendError(res, 409, {'message': '保存前质量拦截：存在阻断级风险', 'issues': chk['issues']});
                    return true;
                  }
                } else if (changedFields.contains('outline')) {
                  final chk = await _guard.runPostCheck(
                    pid,
                    targetType: 'chapter_outline',
                    targetKey: '${ch.chapterNum}',
                    oldText: ch.outline,
                    newText: (body['outline'] ?? '').toString(),
                  );
                  if (chk['ok'] != true) {
                    await BridgeHttp.sendError(res, 409, {'message': '章纲保存前质量拦截：存在阻断级风险', 'issues': chk['issues']});
                    return true;
                  }
                }
              }
              final updated = ch.copyWith(
                title: body.containsKey('title') ? (body['title'] ?? '').toString() : null,
                outline: body.containsKey('outline') ? (body['outline'] ?? '').toString() : null,
                content: body.containsKey('content') ? (body['content'] ?? '').toString() : null,
                summary: body.containsKey('summary') ? (body['summary'] ?? '').toString() : null,
                storyDay: body.containsKey('story_day') ? (body['story_day'] ?? '').toString() : null,
                storyLocation: body.containsKey('story_location') ? (body['story_location'] ?? '').toString() : null,
                updatedAt: _store.nowIso(),
              );
              await _db.updateChapter(updated);
              if (changedFields.contains('outline')) {
                await _guard.markDownstreamDirty(
                  pid,
                  sourceType: 'chapter_outline',
                  sourceKey: '$cid',
                  sourceLabel: '第${ch.chapterNum}章细纲',
                  newText: updated.outline,
                );
              }
              // Snapshot version history on content save
              if (body.containsKey('content') && updated.content.trim().isNotEmpty) {
                final db = await _store.readyDb();
                await db.insert('chapter_versions', {
                  'chapter_id': cid,
                  'label': '保存快照 (${WebnovelEngine.countCleanChars(updated.content)}字)',
                  'content': updated.content,
                  'created_at': _store.nowIso(),
                });
              }
              final refreshed = (await _db.listChapters(pid)).where((c) => c.id == cid).first;
              await BridgeHttp.sendJson(res, _chToJson(refreshed));
              return true;
            }
            if (m == 'DELETE') {
              if (ch.isLocked != 0 || ch.outlineLocked != 0 || ch.contentLocked != 0) {
                await BridgeHttp.sendError(res, 423, '第${ch.chapterNum}章存在锁定保护，禁止删除（请先解锁）');
                return true;
              }
              await _db.deleteChapter(cid);
              await BridgeHttp.sendJson(res, {'ok': true});
              return true;
            }
          }
          if (segs.length == 6 && segs[5] == 'summarize' && m == 'POST') {
            final settings = await _db.getSettings();
            final sum = await _llm.chatCompletion(
              settings,
              [
                {'role': 'system', 'content': '请用 150 字以内提炼本章剧情摘要（时间/地点/出场人物/核心事件/伏笔变化）。'},
                {'role': 'user', 'content': ch.content},
              ],
              tier: 'fast',
              temperature: 0.3,
              scene: 'project.chapter_summary',
              sceneDetail: '第${ch.chapterNum}章',
            );
            final updated = ch.copyWith(summary: sum.trim(), updatedAt: _store.nowIso());
            await _db.updateChapter(updated);
            await BridgeHttp.sendJson(res, _chToJson(updated));
            return true;
          }
          if (segs.length == 6 && segs[5] == 'versions' && m == 'GET') {
            final db = await _store.readyDb();
            final rows = await db.query('chapter_versions', where: 'chapter_id = ?', whereArgs: [cid], orderBy: 'id DESC', limit: 20);
            await BridgeHttp.sendJson(res, rows);
            return true;
          }
          if (segs.length >= 6 && segs[5] == 'scenes') {
            final db = await _store.readyDb();
            if (segs.length == 6 && m == 'GET') {
              final rows = await db.query('chapter_scenes', where: 'chapter_id = ?', whereArgs: [cid], orderBy: 'scene_order ASC, id ASC');
              await BridgeHttp.sendJson(res, rows);
              return true;
            }
            if (segs.length == 6 && m == 'POST') {
              final body = await BridgeHttp.readJsonBody(req);
              final id = await db.insert('chapter_scenes', {
                'project_id': pid,
                'chapter_id': cid,
                'scene_order': (body['scene_order'] as num?)?.toInt() ?? 1,
                'title': (body['title'] ?? '新场景').toString(),
                'pov': (body['pov'] ?? '').toString(),
                'location': (body['location'] ?? '').toString(),
                'conflict': (body['conflict'] ?? '').toString(),
                'target_words': (body['target_words'] as num?)?.toInt() ?? 800,
                'content': (body['content'] ?? '').toString(),
                'status': 'draft',
                'updated_at': _store.nowIso(),
              });
              final row = (await db.query('chapter_scenes', where: 'id = ?', whereArgs: [id])).first;
              await BridgeHttp.sendJson(res, row);
              return true;
            }
            if (segs.length == 7 && m == 'PUT') {
              final sid = int.tryParse(segs[6]) ?? 0;
              final body = await BridgeHttp.readJsonBody(req);
              final upd = <String, Object?>{'updated_at': _store.nowIso()};
              for (final k in const ['title', 'pov', 'location', 'conflict', 'content', 'status', 'scene_order', 'target_words']) {
                if (body.containsKey(k)) upd[k] = body[k];
              }
              await db.update('chapter_scenes', upd, where: 'id = ?', whereArgs: [sid]);
              final row = (await db.query('chapter_scenes', where: 'id = ?', whereArgs: [sid])).first;
              await BridgeHttp.sendJson(res, row);
              return true;
            }
            if (segs.length == 7 && m == 'DELETE') {
              await db.delete('chapter_scenes', where: 'id = ?', whereArgs: [int.tryParse(segs[6]) ?? 0]);
              await BridgeHttp.sendJson(res, {'ok': true});
              return true;
            }
            if (segs.length == 7 && segs[6] == 'split-ai' && m == 'POST') {
              final outlineSrc = ch.outline.trim().isNotEmpty ? ch.outline.trim() : '第${ch.chapterNum}章《${ch.title}》';
              final settings = await _db.getSettings();
              final raw = await _llm.chatCompletion(
                settings,
                [
                  {'role': 'system', 'content': '你是网文原子场景拆解助手。严格返回 JSON 数组，不要多余文字。'},
                  {
                    'role': 'user',
                    'content':
                        '请将以下章纲拆解为 3~4 个原子场景（Scene），严格返回 JSON 数组：\n'
                        '[{"title":"场景名","pov":"主角","location":"地点","conflict":"核心冲突与情绪走势","target_words":700}]\n\n'
                        '章纲：\n$outlineSrc',
                  },
                ],
                tier: 'fast',
                temperature: 0.35,
                scene: 'project.split_scenes',
                sceneDetail: '第${ch.chapterNum}章',
              );
              final items = BridgeHttp.extractJsonArray(raw);
              final now = _store.nowIso();
              final pendingScenes = <Map<String, Object?>>[];
              int order = 1;
              for (final rawItem in items.take(6)) {
                if (rawItem is! Map) continue;
                pendingScenes.add({
                  'project_id': pid,
                  'chapter_id': cid,
                  'scene_order': order++,
                  'title': (rawItem['title'] ?? '场景${order - 1}').toString(),
                  'pov': (rawItem['pov'] ?? '主角').toString(),
                  'location': (rawItem['location'] ?? '').toString(),
                  'conflict': (rawItem['conflict'] ?? '').toString(),
                  'target_words': (_asInt(rawItem['target_words']) ?? 700).clamp(100, 5000),
                  'content': '',
                  'status': 'draft',
                  'updated_at': now,
                });
              }
              if (pendingScenes.isEmpty) {
                await BridgeHttp.sendError(res, 400, '未能拆解出原子场景');
                return true;
              }
              final created = await db.transaction((txn) async {
                await txn.delete('chapter_scenes', where: 'chapter_id = ?', whereArgs: [cid]);
                final rows = <Map<String, dynamic>>[];
                for (final sceneRow in pendingScenes) {
                  final sid = await txn.insert('chapter_scenes', sceneRow);
                  final row = (await txn.query('chapter_scenes', where: 'id = ?', whereArgs: [sid])).first;
                  rows.add(row);
                }
                return rows;
              });
              await BridgeHttp.sendJson(res, created);
              return true;
            }
            if (segs.length == 7 && segs[6] == 'assemble' && m == 'POST') {
              final lockErr = _guard.checkChapterLockReason(ch, const ['content']);
              if (lockErr != null) {
                await BridgeHttp.sendError(res, 423, lockErr);
                return true;
              }
              final rows = await db.query('chapter_scenes', where: 'chapter_id = ?', whereArgs: [cid], orderBy: 'scene_order ASC, id ASC');
              final merged = rows
                  .map((r) => (r['content'] ?? '').toString().trim())
                  .where((s) => s.isNotEmpty)
                  .join('\n\n');
              final updated = ch.copyWith(content: merged, updatedAt: _store.nowIso());
              await _db.updateChapter(updated);
              final refreshed = (await _db.listChapters(pid)).where((c) => c.id == cid).firstOrNull ?? updated;
              await BridgeHttp.sendJson(res, _chToJson(refreshed));
              return true;
            }
          }
          if (segs.length == 6 && segs[5] == 'close-loop' && m == 'POST') {
            if (ch.content.trim().isEmpty) {
              await BridgeHttp.sendError(res, 400, '章节正文为空');
              return true;
            }
            final db = await _store.readyDb();
            final deAi = _formatDeAiReport(ch.content);
            final entities = await db.query('entities', where: 'project_id = ?', whereArgs: [pid]);
            final ledgers = await db.query('ledger_items', where: 'project_id = ?', whereArgs: [pid]);
            final allChs = await _db.listChapters(pid);
            final prevSummaries = allChs
                .where((c) => c.chapterNum < ch.chapterNum && c.summary.trim().isNotEmpty)
                .toList();
            final recentPrev = prevSummaries.length > 3 ? prevSummaries.sublist(prevSummaries.length - 3) : prevSummaries;
            final entText = entities.map((e) => '[${e['category']}] ${e['name']} (${e['status']}): ${e['description']}').join('\n');
            final ledText = ledgers
                .map((l) => '[${l['category']}] ${l['item_name']}: ${(l['text_value'] ?? '').toString().isNotEmpty ? l['text_value'] : '${l['numeric_value']}${l['unit']}'}')
                .join('\n');
            final prevMem = recentPrev.map((c) => '第${c.chapterNum}章《${c.title}》：${c.summary}').join('\n');
            final bodyExcerpt = ch.content.length > 5000 ? ch.content.substring(0, 5000) : ch.content;
            final settings = await _db.getSettings();
            final raw = await _runTrackedTask(
              taskType: 'close_loop',
              title: '写后闭环审计：第${ch.chapterNum}章《${ch.title}》',
              detail: '正在执行吃书一致性审计与摘要提炼...',
              doneDetail: '闭环审计已完成并存档',
              body: () => _llm.chatCompletion(
                settings,
                [
                  {
                    'role': 'system',
                    'content':
                        '你是网文连续性与闭环审计编辑。严格输出合法 JSON：{"summary":"100字内本章精准剧情总结","consistency_issues":[{"severity":"high|medium|low","category":"战力|信息差|物态伤势|价格账本|时间动线|人设","issue":"吃书/战力越界/信息差泄露/物品与伤势物理状态前后矛盾/价格数量与账本口径前后矛盾/时间线与空间动线矛盾","evidence":"25字以内原文冲突摘录","suggestion":"建议"}],"entity_updates":[{"name":"实体名","category":"角色|势力|功法|宝物|地点|伏笔","status":"活跃|已出场|已回收|退场","description":"更新后的状态设定"}],"relation_updates":[{"source":"实体A","target":"实体B","relation_type":"关系","description":"说明"}],"ledger_updates":[]}',
                  },
                  {
                    'role': 'user',
                    'content':
                        '【已知实体】\n${entText.isEmpty ? '（无）' : entText}\n'
                        '【硬账本】\n${ledText.isEmpty ? '（无）' : ledText}\n'
                        '【前文记忆】\n${prevMem.isEmpty ? '（无）' : prevMem}\n\n'
                        '【待审计第${ch.chapterNum}章《${ch.title}》正文】\n$bodyExcerpt',
                  },
                ],
                tier: 'writer',
                temperature: 0.25,
                scene: 'project.close_loop_audit',
                sceneDetail: '第${ch.chapterNum}章',
              ),
            );
            final audit = BridgeHttp.extractJsonObject(raw);
            final summaryText = (audit['summary'] ?? '').toString().trim();
            final now = _store.nowIso();
            if (summaryText.isNotEmpty) {
              await _db.updateChapter(ch.copyWith(summary: summaryText, updatedAt: now));
              await db.insert('chapter_versions', {
                'chapter_id': cid,
                'label': '闭环审计快照 (去AI分:${deAi['score']})',
                'content': ch.content,
                'created_at': now,
              });
            }
            int appliedEnt = 0;
            final entityUpdates = (audit['entity_updates'] as List?) ?? const [];
            for (final item in entityUpdates) {
              if (item is! Map) continue;
              final ename = (item['name'] ?? '').toString().trim();
              if (ename.isEmpty) continue;
              final existing = await db.query('entities', where: 'project_id = ? AND name = ?', whereArgs: [pid, ename], limit: 1);
              if (existing.isNotEmpty) {
                await db.update(
                  'entities',
                  {
                    if ((item['status'] ?? '').toString().trim().isNotEmpty) 'status': item['status'].toString().trim(),
                    if ((item['description'] ?? '').toString().trim().isNotEmpty) 'description': item['description'].toString().trim(),
                    'last_updated_chapter': ch.chapterNum,
                    'updated_at': now,
                  },
                  where: 'id = ?',
                  whereArgs: [existing.first['id']],
                );
              } else {
                await db.insert('entities', {
                  'project_id': pid,
                  'name': ename,
                  'aliases': '',
                  'category': (item['category'] ?? '角色').toString(),
                  'status': (item['status'] ?? '活跃').toString(),
                  'trigger_keywords': ename,
                  'description': (item['description'] ?? '').toString(),
                  'last_updated_chapter': ch.chapterNum,
                  'effective_chapter': ch.chapterNum,
                  'updated_at': now,
                });
              }
              appliedEnt++;
            }
            final closeLoopPayload = {
              'de_ai_report': deAi,
              'summary': summaryText.isNotEmpty ? summaryText : (ch.summary.isNotEmpty ? ch.summary : '已完成结构化审计。'),
              'consistency_issues': (audit['consistency_issues'] as List?) ?? <dynamic>[],
              'entity_updates': entityUpdates,
              'relation_updates': (audit['relation_updates'] as List?) ?? <dynamic>[],
              'ledger_updates': (audit['ledger_updates'] as List?) ?? <dynamic>[],
              'applied_entities_count': appliedEnt,
              'applied_relations_count': 0,
            };
            try {
              await _db.saveAiHistory(
                kind: 'close_loop',
                content: closeLoopPayload,
                title: '闭环审计 · 第${ch.chapterNum}章 (去AI ${deAi['score']}分)',
                projectId: pid,
                chapterId: cid,
              );
            } catch (_) {}
            await BridgeHttp.sendJson(res, closeLoopPayload);
            return true;
          }
          if (segs.length == 6 && segs[5] == 'repair-audit' && m == 'POST') {
            if (ch.content.trim().isEmpty) {
              await BridgeHttp.sendError(res, 400, '章节正文为空');
              return true;
            }
            final body = await BridgeHttp.readJsonBody(req);
            final applyFlag = body['apply'] == true;
            final rawMax = (body['max_patches'] as num?)?.toInt() ?? 6;
            final maxPatches = rawMax.clamp(1, 12);
            final db = await _store.readyDb();
            List<dynamic> rawIssues = [];
            if (body.containsKey('consistency_issues') && body['consistency_issues'] is List) {
              rawIssues = body['consistency_issues'] as List;
            } else {
              final histRows = await db.query(
                'ai_generation_history',
                where: 'kind = ? AND project_id = ? AND chapter_id = ?',
                whereArgs: ['close_loop', pid, cid],
                orderBy: 'id DESC',
                limit: 1,
              );
              if (histRows.isNotEmpty) {
                try {
                  final parsed = jsonDecode((histRows.first['content'] ?? '{}').toString());
                  if (parsed is Map && parsed['consistency_issues'] is List) {
                    rawIssues = parsed['consistency_issues'] as List;
                  }
                } catch (_) {}
              }
            }
            final cleanIssues = WebnovelEngine.filterAuditRepairIssues(
              rawIssues.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList(),
              maxItems: maxPatches,
            );
            if (cleanIssues.isEmpty) {
              await BridgeHttp.sendJson(res, {
                'patched_content': ch.content,
                'applied_patches': <dynamic>[],
                'patches_proposed': 0,
                'patches_applied': 0,
                'skipped_count': 0,
                'preservation_ratio': 1.0,
                'applied_to_chapter': false,
                'source_issues_count': 0,
              });
              return true;
            }
            final proj = await _db.getProject(pid);
            final msgs = WebnovelEngine.buildAuditRepairMessages(
              content: ch.content,
              consistencyIssues: cleanIssues.take(maxPatches).toList(),
              genre: proj?.genre ?? '',
            );
            final settings = await _db.getSettings();
            final raw = await _runTrackedTask(
              taskType: 'audit_repair',
              title: '闭环外科修补：第${ch.chapterNum}章《${ch.title}》',
              detail: '正在生成最小范围逐字修补补丁...',
              doneDetail: '外科修补补丁已生成',
              body: () => _llm.chatCompletion(settings, msgs, temperature: 0.2, scene: 'project.audit_repair'),
            );
            final obj = BridgeHttp.extractJsonObject(raw);
            final proposedRaw = (obj['patches'] as List?) ?? <dynamic>[];
            final proposed = proposedRaw.take(maxPatches).toList();
            final patchRes = WebnovelEngine.applyNonOverlappingSurgicalPatches(ch.content, proposed);
            final patchedContent = patchRes['patched_content'] as String;
            final appliedPatches = patchRes['applied_patches'] as List;
            final skippedCount = patchRes['skipped_count'] as int;
            final presRatio = patchRes['preservation_ratio'] as double;
            bool appliedToChapter = false;
            if (applyFlag && appliedPatches.isNotEmpty && patchedContent != ch.content) {
              final now = _store.nowIso();
              await db.insert('chapter_versions', {
                'chapter_id': cid,
                'label': '闭环修补前 (${appliedPatches.length}处)',
                'content': ch.content,
                'created_at': now,
              });
              await _db.updateChapter(ch.copyWith(content: patchedContent, updatedAt: now));
              appliedToChapter = true;
              try {
                await _db.saveAiHistory(
                  kind: 'audit_repair',
                  content: {
                    'patches_applied': appliedPatches.length,
                    'skipped_count': skippedCount,
                    'preservation_ratio': presRatio,
                    'applied_patches': appliedPatches,
                  },
                  title: '闭环外科修补 · 第${ch.chapterNum}章 (${appliedPatches.length}/${proposed.length})',
                  projectId: pid,
                  chapterId: cid,
                );
              } catch (_) {}
            }
            await BridgeHttp.sendJson(res, {
              'patched_content': patchedContent,
              'applied_patches': appliedPatches,
              'patches_proposed': proposed.length,
              'patches_applied': appliedPatches.length,
              'skipped_count': skippedCount,
              'preservation_ratio': presRatio,
              'applied_to_chapter': appliedToChapter,
              'source_issues_count': cleanIssues.length,
            });
            return true;
          }
        }
      }

      // Entities / Graph / Relations / Ledger / Analytics / V4 tables
      final db = await _store.readyDb();
      if (sub == 'entities') {
        if (segs.length == 4 && m == 'GET') {
          final cat = req.uri.queryParameters['category'] ?? '';
          final incArch = req.uri.queryParameters['include_archived'] == 'true' || req.uri.queryParameters['include_archived'] == '1';
          final archClause = incArch ? '' : ' AND COALESCE(is_archived, 0) = 0';
          final rows = cat.isNotEmpty
              ? await db.query('entities', where: 'project_id = ? AND category = ?$archClause', whereArgs: [pid, cat], orderBy: 'id DESC')
              : await db.query('entities', where: 'project_id = ?$archClause', whereArgs: [pid], orderBy: 'id DESC');
          await BridgeHttp.sendJson(res, rows);
          return true;
        }
        if (segs.length == 4 && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final id = await db.insert('entities', {
            'project_id': pid,
            'name': (body['name'] ?? '未命名实体').toString(),
            'aliases': (body['aliases'] ?? '').toString(),
            'category': (body['category'] ?? '角色').toString(),
            'status': (body['status'] ?? '活跃').toString(),
            'trigger_keywords': (body['trigger_keywords'] ?? '').toString(),
            'description': (body['description'] ?? '').toString(),
            'last_updated_chapter': (body['last_updated_chapter'] as num?)?.toInt() ?? 1,
            'effective_chapter': (body['effective_chapter'] as num?)?.toInt() ?? 1,
            'updated_at': _store.nowIso(),
          });
          await BridgeHttp.sendJson(res, (await db.query('entities', where: 'id = ?', whereArgs: [id])).first);
          return true;
        }
        if (segs.length == 5 && segs[4] == 'extract-from-assets' && m == 'POST') {
          if (proj.worldBible.trim().isEmpty && proj.characterMatrix.trim().isEmpty) {
            await BridgeHttp.sendError(res, 400, '请先生成或填写世界观或人物卡');
            return true;
          }
          final wb = proj.worldBible.length > 3600 ? proj.worldBible.substring(0, 3600) : proj.worldBible;
          final cm = proj.characterMatrix.length > 3600 ? proj.characterMatrix.substring(0, 3600) : proj.characterMatrix;
          final settings = await _db.getSettings();
          final raw = await _llm.chatCompletion(
            settings,
            [
              {'role': 'system', 'content': '你是小说知识图谱与硬账本初始化专家。严格输出合法 JSON 对象，不要多余文字。'},
              {
                'role': 'user',
                'content':
                    '请提取结构化初始设定 JSON：\n'
                    '{"entities":[{"name":"实体名","aliases":"","category":"角色|势力|功法|宝物|地点|伏笔","status":"活跃","trigger_keywords":"关键词","description":"45字内核心设定"}],'
                    '"relations":[{"source":"实体1","target":"实体2","relation_type":"死敌|师徒|上下级|同门|家族|结盟","description":"30字内"}],'
                    '"ledger_items":[{"item_name":"初始境界或资产","category":"境界|货币资产|底牌次数|坐标|其他","numeric_value":0,"unit":"","text_value":"","notes":""}]}\n\n'
                    '世界观：\n${wb.isEmpty ? '（无）' : wb}\n\n人物卡：\n${cm.isEmpty ? '（无）' : cm}',
              },
            ],
            tier: 'fast',
            temperature: 0.2,
            scene: 'project.extract_from_assets',
            sceneDetail: '《${proj.title}》',
          );
          final parsed = BridgeHttp.extractJsonObject(raw);
          final existing = await db.query('entities', where: 'project_id = ?', whereArgs: [pid]);
          final idByName = <String, int>{
            for (final r in existing) (r['name'] ?? '').toString().trim().toLowerCase(): (r['id'] as int),
          };
          final now = _store.nowIso();
          int inserted = 0;
          for (final item in ((parsed['entities'] as List?) ?? const [])) {
            if (item is! Map) continue;
            final ename = (item['name'] ?? '').toString().trim();
            if (ename.isEmpty || idByName.containsKey(ename.toLowerCase())) continue;
            final id = await db.insert('entities', {
              'project_id': pid,
              'name': ename,
              'aliases': (item['aliases'] ?? '').toString(),
              'category': (item['category'] ?? '角色').toString(),
              'status': (item['status'] ?? '活跃').toString(),
              'trigger_keywords': (item['trigger_keywords'] ?? ename).toString(),
              'description': (item['description'] ?? '').toString(),
              'last_updated_chapter': 1,
              'effective_chapter': 1,
              'updated_at': now,
            });
            idByName[ename.toLowerCase()] = id;
            inserted++;
          }
          int relInserted = 0;
          for (final r in ((parsed['relations'] as List?) ?? const [])) {
            if (r is! Map) continue;
            final sid = idByName[(r['source'] ?? '').toString().trim().toLowerCase()];
            final tid = idByName[(r['target'] ?? '').toString().trim().toLowerCase()];
            if (sid == null || tid == null || sid == tid) continue;
            await db.insert('entity_relations', {
              'project_id': pid,
              'source_id': sid,
              'target_id': tid,
              'relation_type': (r['relation_type'] ?? '关联').toString(),
              'description': (r['description'] ?? '').toString(),
              'effective_chapter': 1,
              'created_at': now,
            });
            relInserted++;
          }
          for (final l in ((parsed['ledger_items'] as List?) ?? const [])) {
            if (l is! Map) continue;
            final iname = (l['item_name'] ?? '').toString().trim();
            if (iname.isEmpty) continue;
            await db.insert('ledger_items', {
              'project_id': pid,
              'item_name': iname,
              'category': (l['category'] ?? '其他').toString(),
              'numeric_value': _asDouble(l['numeric_value']) ?? 0.0,
              'unit': (l['unit'] ?? '').toString(),
              'text_value': (l['text_value'] ?? '').toString(),
              'notes': (l['notes'] ?? '').toString(),
              'updated_at': now,
            });
          }
          await BridgeHttp.sendJson(res, {'inserted': inserted, 'relations_inserted': relInserted});
          return true;
        }
        if (segs.length == 5 && m == 'PUT') {
          final eid = int.tryParse(segs[4]) ?? 0;
          final existing = (await db.query('entities', where: 'id = ? AND project_id = ?', whereArgs: [eid, pid], limit: 1)).firstOrNull;
          if (existing == null) {
            await BridgeHttp.sendError(res, 404, '实体不存在');
            return true;
          }
          if (((existing['is_locked'] as num?)?.toInt() ?? 0) != 0) {
            await BridgeHttp.sendError(res, 423, '实体「${existing['name']}」已锁定，禁止修改（请先解锁）');
            return true;
          }
          final body = await BridgeHttp.readJsonBody(req);
          final upd = <String, Object?>{'updated_at': _store.nowIso()};
          for (final k in const ['name', 'aliases', 'category', 'status', 'trigger_keywords', 'description', 'last_updated_chapter', 'effective_chapter', 'is_archived']) {
            if (body.containsKey(k)) upd[k] = body[k];
          }
          await db.update('entities', upd, where: 'id = ? AND project_id = ?', whereArgs: [eid, pid]);
          final row = (await db.query('entities', where: 'id = ? AND project_id = ?', whereArgs: [eid, pid], limit: 1)).first;
          if (body.containsKey('name') || body.containsKey('description') || body.containsKey('status')) {
            await _guard.markDownstreamDirty(
              pid,
              sourceType: 'entity',
              sourceKey: '$eid',
              sourceLabel: '设定实体·${row['name']}',
              newText: (row['description'] ?? '').toString(),
            );
          }
          await BridgeHttp.sendJson(res, row);
          return true;
        }
        if (segs.length == 5 && m == 'DELETE') {
          final eid = int.tryParse(segs[4]) ?? 0;
          final existing = (await db.query('entities', where: 'id = ? AND project_id = ?', whereArgs: [eid, pid], limit: 1)).firstOrNull;
          if (existing == null) {
            await BridgeHttp.sendError(res, 404, '实体不存在');
            return true;
          }
          if (((existing['is_locked'] as num?)?.toInt() ?? 0) != 0) {
            await BridgeHttp.sendError(res, 423, '实体「${existing['name']}」已锁定，禁止删除（请先解锁）');
            return true;
          }
          await db.delete('entities', where: 'id = ? AND project_id = ?', whereArgs: [eid, pid]);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      if (sub == 'graph' && m == 'GET') {
        final nodes = await db.query('entities', where: 'project_id = ?', whereArgs: [pid]);
        final edges = await db.query('entity_relations', where: 'project_id = ?', whereArgs: [pid]);
        await BridgeHttp.sendJson(res, {'nodes': nodes, 'edges': edges});
        return true;
      }
      if (sub == 'relations') {
        if (segs.length == 4 && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final id = await db.insert('entity_relations', {
            'project_id': pid,
            'source_id': (body['source_id'] as num?)?.toInt() ?? 0,
            'target_id': (body['target_id'] as num?)?.toInt() ?? 0,
            'relation_type': (body['relation_type'] ?? '关联').toString(),
            'description': (body['description'] ?? '').toString(),
            'effective_chapter': (body['effective_chapter'] as num?)?.toInt() ?? 1,
            'created_at': _store.nowIso(),
          });
          await BridgeHttp.sendJson(res, (await db.query('entity_relations', where: 'id = ?', whereArgs: [id])).first);
          return true;
        }
        if (segs.length == 5 && m == 'PUT') {
          final rid = int.tryParse(segs[4]) ?? 0;
          final body = await BridgeHttp.readJsonBody(req);
          if (body.containsKey('source_name') || body.containsKey('target_name')) {
            try {
              final row = await _guard.upsertCharacterEdgeByName(
                pid,
                sourceName: (body['source_name'] ?? '').toString(),
                targetName: (body['target_name'] ?? '').toString(),
                relationType: (body['relation_type'] ?? '关联').toString(),
                description: (body['description'] ?? '').toString(),
                effectiveChapter: _asInt(body['effective_chapter']) ?? 0,
                relationId: rid,
              );
              await BridgeHttp.sendJson(res, row);
            } on ArgumentError catch (e) {
              await BridgeHttp.sendError(res, 400, e.message);
            }
            return true;
          }
          final existing = (await db.query('entity_relations', where: 'id = ? AND project_id = ?', whereArgs: [rid, pid], limit: 1)).firstOrNull;
          if (existing == null) {
            await BridgeHttp.sendError(res, 404, '关系边不存在');
            return true;
          }
          final upd = <String, Object?>{};
          for (final k in const ['source_id', 'target_id', 'effective_chapter']) {
            if (body.containsKey(k)) upd[k] = _asInt(body[k]) ?? existing[k];
          }
          for (final k in const ['relation_type', 'description']) {
            if (body.containsKey(k)) upd[k] = (body[k] ?? '').toString();
          }
          if (upd.isNotEmpty) {
            await db.update('entity_relations', upd, where: 'id = ? AND project_id = ?', whereArgs: [rid, pid]);
          }
          await BridgeHttp.sendJson(res, (await db.query('entity_relations', where: 'id = ? AND project_id = ?', whereArgs: [rid, pid])).first);
          return true;
        }
        if (segs.length == 5 && m == 'DELETE') {
          await db.delete('entity_relations', where: 'id = ? AND project_id = ?', whereArgs: [int.tryParse(segs[4]) ?? 0, pid]);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      if (sub == 'ledger') {
        if (segs.length == 5 && segs[4] == 'transactions') {
          if (m == 'GET') {
            final rows = await db.query('ledger_transactions', where: 'project_id = ?', whereArgs: [pid], orderBy: 'id DESC', limit: 80);
            await BridgeHttp.sendJson(res, rows);
            return true;
          }
          if (m == 'POST') {
            final body = await BridgeHttp.readJsonBody(req);
            final delta = (body['delta_value'] as num?)?.toDouble() ?? 0.0;
            final absVal = (body['absolute_value'] as num?)?.toDouble();
            final id = await db.insert('ledger_transactions', {
              'project_id': pid,
              'chapter_num': (body['chapter_num'] as num?)?.toInt() ?? 0,
              'item_name': (body['item_name'] ?? '').toString(),
              'category': (body['category'] ?? '其他').toString(),
              'delta_value': delta,
              'balance_after': absVal ?? delta,
              'unit': (body['unit'] ?? '').toString(),
              'text_value': (body['text_value'] ?? '').toString(),
              'reason': (body['reason'] ?? '').toString(),
              'created_at': _store.nowIso(),
            });
            await BridgeHttp.sendJson(res, (await db.query('ledger_transactions', where: 'id = ?', whereArgs: [id])).first);
            return true;
          }
        }
        if (segs.length == 4 && m == 'GET') {
          final rows = await db.query('ledger_items', where: 'project_id = ?', whereArgs: [pid], orderBy: 'id DESC');
          await BridgeHttp.sendJson(res, rows);
          return true;
        }
        if (segs.length == 4 && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final id = await db.insert('ledger_items', {
            'project_id': pid,
            'item_name': (body['item_name'] ?? '').toString(),
            'category': (body['category'] ?? '其他').toString(),
            'numeric_value': (body['numeric_value'] as num?)?.toDouble() ?? 0.0,
            'unit': (body['unit'] ?? '').toString(),
            'text_value': (body['text_value'] ?? '').toString(),
            'notes': (body['notes'] ?? '').toString(),
            'updated_at': _store.nowIso(),
          });
          await BridgeHttp.sendJson(res, (await db.query('ledger_items', where: 'id = ?', whereArgs: [id])).first);
          return true;
        }
        if (segs.length == 5 && m == 'PUT') {
          final lid = int.tryParse(segs[4]) ?? 0;
          final body = await BridgeHttp.readJsonBody(req);
          final upd = <String, Object?>{'updated_at': _store.nowIso()};
          for (final k in const ['item_name', 'category', 'numeric_value', 'unit', 'text_value', 'notes']) {
            if (body.containsKey(k)) upd[k] = body[k];
          }
          await db.update('ledger_items', upd, where: 'id = ?', whereArgs: [lid]);
          await BridgeHttp.sendJson(res, (await db.query('ledger_items', where: 'id = ?', whereArgs: [lid])).first);
          return true;
        }
        if (segs.length == 5 && m == 'DELETE') {
          await db.delete('ledger_items', where: 'id = ?', whereArgs: [int.tryParse(segs[4]) ?? 0]);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      if (sub == 'author-exemplars') {
        if (segs.length == 4 && m == 'GET') {
          await BridgeHttp.sendJson(res, await db.query('author_exemplars', where: 'project_id = ?', whereArgs: [pid], orderBy: 'id DESC'));
          return true;
        }
        if (segs.length == 4 && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final id = await db.insert('author_exemplars', {
            'project_id': pid,
            'scene_type': (body['scene_type'] ?? 'global').toString(),
            'label': (body['label'] ?? '').toString(),
            'excerpt': (body['excerpt'] ?? '').toString(),
            'created_at': _store.nowIso(),
          });
          await BridgeHttp.sendJson(res, (await db.query('author_exemplars', where: 'id = ?', whereArgs: [id])).first);
          return true;
        }
        if (segs.length == 5 && m == 'DELETE') {
          await db.delete('author_exemplars', where: 'id = ?', whereArgs: [int.tryParse(segs[4]) ?? 0]);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      if (sub == 'character-voices') {
        if (segs.length == 4 && m == 'GET') {
          final rows = await db.query('character_voices', where: 'project_id = ?', whereArgs: [pid], orderBy: 'id DESC');
          await BridgeHttp.sendJson(
            res,
            rows
                .map((r) => {
                      'id': r['id'],
                      'project_id': r['project_id'],
                      'name': r['name'],
                      'speech_pattern': r['speech_pattern'],
                      'catchphrases': r['catchphrases'],
                      'taboos': r['taboos'],
                      'address_map': _tryDecodeMap(r['address_map_json']),
                      'sample_lines': _tryDecodeList(r['sample_lines_json']),
                      'updated_at': r['updated_at'],
                    })
                .toList(),
          );
          return true;
        }
        if (segs.length == 4 && m == 'POST') {
          final body = await BridgeHttp.readJsonBody(req);
          final now = _store.nowIso();
          final id = await db.insert('character_voices', {
            'project_id': pid,
            'name': (body['name'] ?? '').toString(),
            'speech_pattern': (body['speech_pattern'] ?? '').toString(),
            'catchphrases': (body['catchphrases'] ?? '').toString(),
            'taboos': (body['taboos'] ?? '').toString(),
            'address_map_json': jsonEncode(body['address_map'] ?? const {}),
            'sample_lines_json': jsonEncode(body['sample_lines'] ?? const []),
            'updated_at': now,
          });
          await BridgeHttp.sendJson(res, {...body, 'id': id, 'project_id': pid, 'updated_at': now});
          return true;
        }
        if (segs.length == 5 && m == 'DELETE') {
          await db.delete('character_voices', where: 'id = ?', whereArgs: [int.tryParse(segs[4]) ?? 0]);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      if (sub == 'analytics' && m == 'GET') {
        final chs = await _db.listChapters(pid);
        final ents = await db.query('entities', where: 'project_id = ?', whereArgs: [pid]);
        final led = await db.query('ledger_items', where: 'project_id = ?', whereArgs: [pid]);
        final totalWords = chs.fold<int>(0, (s, c) => s + c.wordCount);
        await BridgeHttp.sendJson(res, {
          'total_chapters': chs.length,
          'total_words': totalWords,
          'total_entities': ents.length,
          'open_foreshadows': ents.where((e) => e['category'] == '伏笔' && e['status'] != '已回收').length,
          'closed_foreshadows': ents.where((e) => e['category'] == '伏笔' && e['status'] == '已回收').length,
          'ledger': led,
          'chapter_stats': chs.map((c) {
            final rep = WebnovelEngine.runDeAiCheck(c.content);
            return {
              'chapter_num': c.chapterNum,
              'title': c.title,
              'word_count': c.wordCount,
              'dialogue_ratio': rep.dialogueRatio,
              'de_ai_score': rep.score,
              'thrill_density': 5,
              'has_summary': c.summary.trim().isNotEmpty,
            };
          }).toList(),
        });
        return true;
      }

      if (sub == 'pacing-radar' && m == 'GET') {
        final chs = await _db.listChapters(pid);
        final openForeshadows = await db.query(
          'entities',
          columns: ['id', 'name', 'description', 'last_updated_chapter'],
          where: "project_id = ? AND category = '伏笔' AND status != '已回收'",
          whereArgs: [pid],
        );
        final warnings = <String>[];
        int dryStreak = 0;
        int streakStart = 0;
        final climaxRe = RegExp(r'打脸|突破|震惊|反杀|获得|斩|轰|钩子|危机|杀|逆转');
        for (final c in chs) {
          final blob = '${c.outline}\n${c.content}';
          if (climaxRe.hasMatch(blob)) {
            if (dryStreak >= 3) {
              warnings.add('第 $streakStart–${c.chapterNum - 1} 章（连续 $dryStreak 章）未检测到明显爽点或冲突结构，存在水文卡文风险');
            }
            dryStreak = 0;
            streakStart = 0;
          } else {
            if (dryStreak == 0) streakStart = c.chapterNum;
            dryStreak++;
          }
        }
        if (dryStreak >= 3 && chs.isNotEmpty) {
          warnings.add('第 $streakStart–${chs.last.chapterNum} 章（连续 $dryStreak 章）未检测到明显爽点或冲突结构，存在水文卡文风险');
        }
        await BridgeHttp.sendJson(res, {
          'total_chapters': chs.length,
          'total_words': chs.fold<int>(0, (s, c) => s + c.wordCount),
          'open_foreshadows': openForeshadows,
          'warnings': warnings,
        });
        return true;
      }

      if (sub == 'foreshadow-dashboard' && m == 'GET') {
        final chs = await _db.listChapters(pid);
        final latest = chs.isEmpty ? 0 : chs.last.chapterNum;
        final rows = await db.query(
          'entities',
          where: "project_id = ? AND category = '伏笔'",
          whereArgs: [pid],
          orderBy: 'effective_chapter ASC, id DESC',
        );
        final items = <Map<String, dynamic>>[];
        int overdueCount = 0;
        int openCount = 0;
        for (final r in rows) {
          final planted = ((r['effective_chapter'] as num?)?.toInt() ?? 0) > 0
              ? (r['effective_chapter'] as num).toInt()
              : ((r['last_updated_chapter'] as num?)?.toInt() ?? 0);
          final lastUpd = ((r['last_updated_chapter'] as num?)?.toInt() ?? planted);
          final isClosed = (r['status'] ?? '').toString() == '已回收';
          final elapsed = latest > 0 ? (latest - lastUpd).clamp(0, 999999) : 0;
          final String urgency;
          if (isClosed) {
            urgency = 'closed';
          } else {
            openCount++;
            if (elapsed >= 25) {
              urgency = 'overdue';
              overdueCount++;
            } else if (elapsed >= 12) {
              urgency = 'reminder';
            } else {
              urgency = 'healthy';
            }
          }
          items.add({
            'id': r['id'],
            'name': r['name'],
            'status': r['status'],
            'description': r['description'],
            'planted_chapter': planted,
            'last_updated_chapter': lastUpd,
            'elapsed_chapters': elapsed,
            'urgency': urgency,
            'updated_at': r['updated_at'],
          });
        }
        await BridgeHttp.sendJson(res, {
          'latest_chapter': latest,
          'total_count': items.length,
          'open_count': openCount,
          'overdue_count': overdueCount,
          'items': items,
        });
        return true;
      }

      if (sub == 'pacing-wave' && m == 'GET') {
        final chs = await _db.listChapters(pid);
        await BridgeHttp.sendJson(res, {
          'project_title': proj.title,
          'points': chs.map((c) {
            final rep = WebnovelEngine.runDeAiCheck(c.content);
            return {
              'chapter_num': c.chapterNum,
              'title': c.title,
              'word_count': c.wordCount,
              'tension_score': 6,
              'dialogue_ratio': rep.dialogueRatio,
              'avg_sentence_len': rep.avgSentenceLen,
              'de_ai_score': rep.score,
              'patterns': <String>[],
              'story_day': c.storyDay,
              'story_location': c.storyLocation,
            };
          }).toList(),
          'benchmark': null,
        });
        return true;
      }

      if (sub == 'self-search' && m == 'GET') {
        final kw = (req.uri.queryParameters['q'] ?? '').trim().toLowerCase();
        final chs = await _db.listChapters(pid);
        final hits = <Map<String, dynamic>>[];
        if (kw.isNotEmpty) {
          for (final c in chs) {
            final idx = c.content.toLowerCase().indexOf(kw);
            if (idx >= 0) {
              final s = (idx - 40).clamp(0, c.content.length);
              final e = (idx + 120).clamp(0, c.content.length);
              hits.add({
                'chapter_id': c.id,
                'chapter_num': c.chapterNum,
                'chapter_title': c.title,
                'excerpt': c.content.substring(s, e),
                'score': 1.0,
              });
            }
          }
        }
        await BridgeHttp.sendJson(res, {'results': hits});
        return true;
      }

      if (sub == 'find-replace' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final find = (body['find_text'] ?? '').toString();
        final repl = (body['replace_text'] ?? '').toString();
        int chUpdated = 0;
        int occ = 0;
        if (find.isNotEmpty) {
          final chs = await _db.listChapters(pid);
          for (final c in chs) {
            if (c.content.contains(find)) {
              final count = find.allMatches(c.content).length;
              occ += count;
              chUpdated++;
              await _db.updateChapter(c.copyWith(content: c.content.replaceAll(find, repl), updatedAt: _store.nowIso()));
            }
          }
        }
        await BridgeHttp.sendJson(res, {
          'ok': true,
          'chapters_updated': chUpdated,
          'occurrences_replaced': occ,
          'entities_updated': 0,
        });
        return true;
      }
    }

    return false;
  }

  // ==================== /api/rag/* ====================
  Future<bool> _handleRag(HttpRequest req, String path, List<String> segs) async {
    final m = req.method;
    final res = req.response;

    if (path == '/api/rag/tags' && m == 'GET') {
      await BridgeHttp.sendJson(res, {'tags': ['金手指', '生死战斗', '打脸装逼', '对话博弈', '悬念钩子', '剧情推进']});
      return true;
    }
    if (path == '/api/rag/dimensions' && m == 'GET') {
      await BridgeHttp.sendJson(res, {
        'dimensions': WebnovelEngine.searchDimensions.map((d) => {'key': d.key, 'label': d.label}).toList(),
      });
      return true;
    }
    if (path == '/api/rag/books' && m == 'GET') {
      final books = await _db.listRagBooks();
      await BridgeHttp.sendJson(res, books.map(_ragBookToJson).toList());
      return true;
    }
    if (path == '/api/rag/import' && m == 'POST') {
      final mp = await BridgeHttp.readMultipart(req);
      final bytes = mp.fileBytes ?? [];
      final fileName = mp.fileName ?? 'book.txt';
      final rawText = _storage.extractTextFromFileBytes(fileName, bytes);
      if (rawText.trim().isEmpty) {
        await BridgeHttp.sendError(res, 400, '未能从文件中提取可读文本（请检查文件是否损坏）');
        return true;
      }
      final title = (mp.fields['title'] ?? '').trim().isNotEmpty
          ? mp.fields['title']!.trim()
          : fileName.replaceAll(RegExp(r'\.(txt|md|epub)$', caseSensitive: false), '');
      final author = (mp.fields['author'] ?? '').trim();
      final created = await _db.importRagBook(
        title: title,
        author: author,
        fileName: fileName,
        rawText: rawText,
      );
      await BridgeHttp.sendJson(res, {..._ragBookToJson(created), 'async': false});
      return true;
    }
    if (segs.length >= 4 && segs[2] == 'jobs') {
      final jobId = Uri.decodeComponent(segs[3]);
      if (segs.length == 4 && m == 'GET') {
        final job = _ragJobs[jobId];
        if (job != null) {
          await BridgeHttp.sendJson(res, job);
          return true;
        }
        await BridgeHttp.sendError(res, 404, '任务不存在');
        return true;
      }
      if (segs.length == 5 && segs[4] == 'cancel' && m == 'POST') {
        _cancelledRagJobs.add(jobId);
        await _store.updateTask(jobId, status: 'cancelled', detail: '已取消');
        if (_ragJobs.containsKey(jobId)) {
          _ragJobs[jobId]!['stage'] = 'cancelled';
          _ragJobs[jobId]!['detail'] = '已取消全本拆书任务';
        }
        await BridgeHttp.sendJson(res, {'ok': true});
        return true;
      }
    }
    if (path == '/api/rag/import-chunks' && m == 'POST') {
      final mp = await BridgeHttp.readMultipart(req);
      final decoded = SyncCodec.unpack(mp.fileBytes ?? const <int>[]);
      final cnt = await _db.importRagPayloadJson(decoded);
      await BridgeHttp.sendJson(res, {'ok': true, 'imported': List.generate(cnt, (i) => {'book_id': i + 1, 'title': '已导入参考书', 'chunks': 1})});
      return true;
    }
    if (path == '/api/rag/sync-push' && m == 'POST') {
      final s = await _db.getSettings();
      final cnt = await _obj.pushRagLibraryToCloud(s, _db);
      await BridgeHttp.sendJson(res, {'ok': true, 'url': ObjectStorageService.ragManifestKey, 'books_count': cnt});
      return true;
    }
    if (path == '/api/rag/sync-pull' && m == 'POST') {
      final force = req.uri.queryParameters['force'] == 'true' || req.uri.queryParameters['force'] == '1';
      final s = await _db.getSettings();
      final cnt = await _obj.pullRagLibraryFromCloud(s, _db, force: force);
      await BridgeHttp.sendJson(res, {'ok': true, 'books_count': cnt});
      return true;
    }
    if (path == '/api/rag/search' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final qStr = (body['query'] ?? '').toString();
      final dim = (body['dimension'] ?? 'all').toString();
      final topK = ((body['top_k'] as num?)?.toInt() ?? 12).clamp(1, 30);
      final bookIds = (body['book_ids'] as List?)?.map((e) => (e as num).toInt()).toList();
      final hits = await _db.searchRagChunks(
        qStr,
        bookId: (bookIds != null && bookIds.length == 1) ? bookIds.first : null,
        dimension: dim == 'all' ? null : dim,
        topK: topK,
      );
      await BridgeHttp.sendJson(res, {'results': hits.map(_ragChunkToJson).toList()});
      return true;
    }
    if (path == '/api/rag/formulas' && m == 'GET') {
      final db = await _store.readyDb();
      final rows = await db.query('trope_formulas', orderBy: 'id DESC');
      await BridgeHttp.sendJson(
        res,
        rows
            .map((r) => {
                  'id': r['id'],
                  'title': r['title'],
                  'category': r['category'],
                  'source_book': r['source_book'],
                  'steps_md': r['steps_md'],
                  'tags': _tryDecodeList(r['tags_json']),
                  'created_at': r['created_at'],
                })
            .toList(),
      );
      return true;
    }
    if (segs.length == 4 && segs[2] == 'formulas' && m == 'DELETE') {
      final db = await _store.readyDb();
      final fid = int.tryParse(segs[3]) ?? 0;
      final existing = await db.query('trope_formulas', columns: ['title'], where: 'id = ?', whereArgs: [fid], limit: 1);
      await db.delete('trope_formulas', where: 'id = ?', whereArgs: [fid]);
      if (existing.isNotEmpty) {
        final fTitle = (existing.first['title'] ?? '').toString().trim();
        if (fTitle.isNotEmpty) {
          await _db.recordSyncTombstone('trope_formula', fTitle);
        }
      }
      await BridgeHttp.sendJson(res, {'ok': true});
      return true;
    }
    if (path == '/api/rag/extract-formula' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final chunkIds = ((body['chunk_ids'] as List?) ?? const [])
          .map((e) => (e as num?)?.toInt() ?? 0)
          .where((id) => id > 0)
          .toList();
      if (chunkIds.isEmpty) {
        await BridgeHttp.sendError(res, 400, '请先选择至少 1 个切片');
        return true;
      }
      final chunks = await _db.getRagChunksByIds(chunkIds);
      if (chunks.isEmpty) {
        await BridgeHttp.sendError(res, 404, '未找到选中的切片');
        return true;
      }
      final snippet = chunks.map((c) => c.content).join('\n\n---\n\n');
      final bounded = snippet.length > 3600 ? '${snippet.substring(0, 1800)}\n...\n${snippet.substring(snippet.length - 1800)}' : snippet;
      final sourceBook = chunks.map((c) => c.bookTitle.isNotEmpty ? c.bookTitle : '参考书').toSet().join(', ');
      final settings = await _db.getSettings();
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content': '你是男频网文黄金拆解主编。从标杆原文中提炼可复用的剧情桥段公式，严格返回 JSON：{"title":"公式名","category":"爽点桥段|打脸节奏|金手指兑现|悬念钩子","steps_md":"1. ...\\n2. ...\\n3. ...","tags":["标签1","标签2"]}',
          },
          {'role': 'user', 'content': bounded},
        ],
        tier: 'fast',
        temperature: 0.35,
        scene: 'rag.extract_formula',
        sceneDetail: sourceBook,
      );
      final data = BridgeHttp.extractJsonObject(raw);
      final stepsMd = (data['steps_md'] ?? '').toString().trim();
      if (stepsMd.isEmpty) {
        await BridgeHttp.sendError(res, 422, '未能提炼出有效的桥段骨架（steps_md 为空），请重试');
        return true;
      }
      final customTitle = (body['title'] ?? '').toString().trim();
      final fTitle = customTitle.isNotEmpty ? customTitle : (data['title'] ?? '通用桥段公式').toString().trim();
      final fCat = (data['category'] ?? '爽点桥段').toString().trim();
      final tags = ((data['tags'] as List?) ?? const []).map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList();
      final db = await _store.readyDb();
      final now = _store.nowIso();
      final id = await db.insert('trope_formulas', {
        'title': fTitle,
        'category': fCat,
        'source_book': sourceBook,
        'steps_md': stepsMd,
        'tags_json': jsonEncode(tags),
        'created_at': now,
      });
      await _db.clearSyncTombstone('trope_formula', fTitle);
      await BridgeHttp.sendJson(res, {
        'id': id,
        'title': fTitle,
        'category': fCat,
        'source_book': sourceBook,
        'steps_md': stepsMd,
        'tags': tags,
        'created_at': now,
      });
      return true;
    }
    if (path == '/api/rag/fusion-history' && m == 'GET') {
      final db = await _store.readyDb();
      final rows = await db.query('fusion_history', orderBy: 'id DESC', limit: 30);
      await BridgeHttp.sendJson(
        res,
        rows
            .map((r) => {
                  'id': r['id'],
                  'source_books': _tryDecodeList(r['source_books_json']),
                  'extra_focus': r['extra_focus'],
                  'note': r['note'],
                  'proposals': _tryDecodeList(r['proposals_json']),
                  'created_at': r['created_at'],
                })
            .toList(),
      );
      return true;
    }
    if (segs.length == 4 && segs[2] == 'fusion-history' && m == 'DELETE') {
      final db = await _store.readyDb();
      await db.delete('fusion_history', where: 'id = ?', whereArgs: [int.tryParse(segs[3]) ?? 0]);
      await BridgeHttp.sendJson(res, {'ok': true});
      return true;
    }
    if (path == '/api/rag/fuse-books' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final bookIds = ((body['book_ids'] as List?) ?? const []).map((e) => int.tryParse(e.toString()) ?? 0).where((e) => e > 0).toList();
      final reportIds = ((body['report_ids'] as List?) ?? const []).map((e) => int.tryParse(e.toString()) ?? 0).where((e) => e > 0).toList();
      if (bookIds.length + reportIds.length < 2 || bookIds.length + reportIds.length > 5) {
        await BridgeHttp.sendError(res, 400, '请至少选择 2 本、最多 5 本参考书或榜单拆书作品进行融合');
        return true;
      }
      final focus = (body['extra_focus'] ?? '').toString().trim();
      final snippets = <String>[];
      final sourceTitles = <String>[];
      if (bookIds.isNotEmpty) {
        final allBooks = await _db.listRagBooks();
        final bookMap = {for (final b in allBooks) if (b.id != null) b.id!: b};
        for (final bid in bookIds) {
          final b = bookMap[bid];
          if (b == null) continue;
          final chunks = await _db.listBookChunks(bid, limit: 5);
          final chText = chunks.map((c) {
            final t = c.summary.isNotEmpty ? c.summary : (c.content.length > 240 ? c.content.substring(0, 240) : c.content);
            return '  - [${c.chapterTitle}] $t';
          }).join('\n');
          snippets.add('【参考书库·全文】《${b.title}》（${b.author.isNotEmpty ? b.author : '未知作者'}）:\n$chText');
          sourceTitles.add(b.title);
        }
      }
      if (reportIds.isNotEmpty) {
        final allReps = await _db.listBookReports();
        final repMap = {for (final r in allReps) if (r.id != null) r.id!: r};
        for (final rid in reportIds) {
          final r = repMap[rid];
          if (r == null) continue;
          final lines = extractFusionReportLines(r.reportJson);
          if (lines.isEmpty && r.synopsis.isNotEmpty) {
            lines.add('简介：${r.synopsis.length > 220 ? r.synopsis.substring(0, 220) : r.synopsis}');
          }
          final conf = r.sourceMode == 'local_rag_fulltext' ? '高置信度·全文实拆' : (r.sourceMode == 'online_free_chapters' ? '中置信度·免费章实拆' : '低置信度·元数据推演（仅参考题材与卖点切口，勿照搬推演细节）');
          snippets.add('【拆书报告·$conf】《${r.title}》（${r.category.isNotEmpty ? r.category : '未分类'}）:\n${lines.map((e) => '  - $e').join('\n')}');
          sourceTitles.add(r.title);
        }
      }
      if (snippets.length < 2) {
        await BridgeHttp.sendError(res, 400, '有效样本不足 2 本，请重新勾选');
        return true;
      }
      final settings = await _db.getSettings();
      final focusLine = focus.isNotEmpty ? '\n作者额外融合偏好：$focus' : '';
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                fuseBooksSystemPrompt,
          },
          {
            'role': 'user',
            'content': '请融合以下作品生成 3 套差异化新书选题：$focusLine\n\n${snippets.join('\n\n')}',
          },
        ],
        tier: 'architect',
        temperature: 0.75,
        scene: 'rag.fuse_books',
        sceneDetail: sourceTitles.join(' + '),
      );
      final obj = BridgeHttp.extractJsonObject(raw);
      final proposals = ((obj['proposals'] as List?) ?? []).take(3).toList();
      if (proposals.isEmpty) {
        await BridgeHttp.sendError(res, 400, '未能解析出融合选题方案，请重试');
        return true;
      }
      final db = await _store.readyDb();
      final hid = await db.insert('fusion_history', {
        'source_books_json': jsonEncode(sourceTitles),
        'extra_focus': focus,
        'note': '初始融合（${proposals.length} 套）',
        'proposals_json': jsonEncode(proposals),
        'created_at': _store.nowIso(),
      });
      await BridgeHttp.sendJson(res, {
        'history_id': hid,
        'proposals': proposals,
        'source_books': sourceTitles,
      });
      return true;
    }
    if (path == '/api/rag/fusion-refine' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final origProposals = ((body['proposals'] as List?) ?? const []).toList();
      if (origProposals.isEmpty) {
        await BridgeHttp.sendError(res, 400, '没有可调整的融合方案');
        return true;
      }
      final instruction = (body['instruction'] ?? body['extra_focus'] ?? '').toString().trim();
      if (instruction.isEmpty) {
        await BridgeHttp.sendError(res, 400, '请输入你的调整要求');
        return true;
      }
      final rawIdxs = ((body['selected_indices'] as List?) ?? const []).map((e) => int.tryParse(e.toString()) ?? -1).where((i) => i >= 0 && i < origProposals.length).toList();
      final indices = rawIdxs.isNotEmpty ? rawIdxs : List<int>.generate(origProposals.length, (i) => i);
      final targets = [for (final i in indices) origProposals[i]];
      final srcBooks = ((body['source_books'] as List?) ?? const []).map((e) => e.toString()).toList();
      final srcLine = srcBooks.isNotEmpty ? srcBooks.map((e) => '《$e》').join(' + ') : '多本参考样本';
      final settings = await _db.getSettings();
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                fusionRefineSystemPrompt,
          },
          {
            'role': 'user',
            'content': '【目标输出数量】请严格返回 ${targets.length} 套调整后的方案（与输入数量一致）。\n【融合样本来源】$srcLine\n【当前待调整方案】\n${jsonEncode(targets)}\n\n【作者二次调整要求】\n$instruction',
          },
        ],
        tier: 'architect',
        temperature: 0.7,
        scene: 'rag.fusion_refine',
        sceneDetail: srcLine,
      );
      final obj = BridgeHttp.extractJsonObject(raw);
      final refined = (obj['proposals'] as List?) ?? const [];
      if (refined.isEmpty) {
        await BridgeHttp.sendError(res, 400, '融合方案二次调整解析失败，请重试');
        return true;
      }
      final merged = List<dynamic>.from(origProposals);
      for (var pos = 0; pos < indices.length; pos++) {
        if (pos < refined.length && refined[pos] is Map) {
          merged[indices[pos]] = refined[pos];
        }
      }
      final db = await _store.readyDb();
      final note = '二次微调（${indices.length}/${merged.length} 套）：${instruction.length > 40 ? instruction.substring(0, 40) : instruction}';
      final hid = await db.insert('fusion_history', {
        'source_books_json': jsonEncode(srcBooks),
        'extra_focus': (body['extra_focus'] ?? '').toString(),
        'note': note,
        'proposals_json': jsonEncode(merged),
        'created_at': _store.nowIso(),
      });
      await BridgeHttp.sendJson(res, {
        'history_id': hid,
        'proposals': merged,
        'source_books': srcBooks,
      });
      return true;
    }

    if (segs.length >= 4 && segs[2] == 'books') {
      final bid = int.tryParse(segs[3]) ?? 0;
      if (segs.length == 4 && m == 'DELETE') {
        await _db.deleteRagBook(bid);
        await BridgeHttp.sendJson(res, {'ok': true});
        return true;
      }
      if (segs.length == 5 && segs[4] == 'chunks' && m == 'GET') {
        final limit = int.tryParse(req.uri.queryParameters['limit'] ?? '60') ?? 60;
        final chunks = await _db.listBookChunks(bid, limit: limit);
        await BridgeHttp.sendJson(res, chunks.map(_ragChunkToJson).toList());
        return true;
      }
      if (segs.length == 5 && segs[4] == 'macro-analyze' && m == 'POST') {
        final chunks = await _db.listBookChunks(bid, limit: 20);
        final settings = await _db.getSettings();
        final sample = chunks.map((c) => '### ${c.chapterTitle}\n${c.content}').join('\n\n');
        final raw = await _llm.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '你是资深网文拆书编辑。严格返回合法 JSON：{"story_overview":"故事概述","world_bible":"世界观与金手指","character_cards":[],"character_relations":"关系网","golden_three_chapters":"黄金三章","plot_and_pacing":"节奏结构","style_and_techniques":"文风与技法"}',
            },
            {'role': 'user', 'content': sample.length > 10000 ? sample.substring(0, 10000) : sample},
          ],
          tier: 'architect',
          temperature: 0.45,
          scene: 'rag.book_report',
          sceneDetail: '书库#$bid',
        );
        final rep = BridgeHttp.extractJsonObject(raw);
        await _db.updateBookReport(bid, jsonEncode(rep));
        await BridgeHttp.sendJson(res, {'book_id': bid, 'report': rep});
        return true;
      }
      if (segs.length == 5 && segs[4] == 'upload-object-storage' && m == 'POST') {
        final s = await _db.getSettings();
        final url = await _obj.uploadSingleRagBook(s, _db, bid);
        final chunks = await _db.listBookChunks(bid, limit: 500);
        await BridgeHttp.sendJson(res, {'ok': true, 'url': url, 'chunks': chunks.length});
        return true;
      }
      if (segs.length == 5 && segs[4] == 'export-chunks' && m == 'GET') {
        final data = await _db.exportRagBookJson(bid);
        final bookObj = (data['book'] as Map?) ?? const {};
        final title = (bookObj['title'] ?? 'book_$bid').toString();
        final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
        final encoded = Uri.encodeComponent('${safe.isEmpty ? 'book_$bid' : safe}_rag_chunks.json');
        res.statusCode = 200;
        res.headers.contentType = ContentType.json;
        res.headers.set('Content-Disposition', "attachment; filename*=UTF-8''$encoded");
        res.add(utf8.encode(const JsonEncoder.withIndent('  ').convert(data)));
        await res.close();
        return true;
      }
      if (segs.length == 5 && segs[4] == 'deep-analyze' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final maxChunks = ((body['max_chunks'] as num?)?.toInt() ?? 40).clamp(1, 200);
        final analyzed = await _deepAnalyzePendingChunks(bid, maxChunks: maxChunks);
        await BridgeHttp.sendJson(res, {
          'analyzed': analyzed,
          'message': analyzed == 0 ? '所有切片均已完成深度分析' : '已完成 $analyzed 个切片的深度分析',
        });
        return true;
      }
      if (segs.length == 5 && segs[4] == 'deep-analyze-all' && m == 'POST') {
        final jobId = 'rag_${DateTime.now().millisecondsSinceEpoch}_${++_ragJobSeq}';
        _ragJobs[jobId] = {
          'job_id': jobId,
          'stage': 'running',
          'progress': 5,
          'detail': '正在启动全本切片深度拆解...',
          'error': null,
          'book': null,
        };
        await _store.createTask(
          id: jobId,
          taskType: 'rag_deep_analyze',
          title: '全本切片深度拆解 (#$bid)',
          detail: '正在解析参考书切片...',
        );
        unawaited(() async {
          try {
            final cnt = await _deepAnalyzePendingChunks(bid, maxChunks: 500, jobId: jobId);
            final books = await _db.listRagBooks();
            final book = books.where((b) => b.id == bid).firstOrNull;
            final cancelled = _cancelledRagJobs.contains(jobId);
            _ragJobs[jobId]!['stage'] = cancelled ? 'cancelled' : 'done';
            _ragJobs[jobId]!['progress'] = 100;
            _ragJobs[jobId]!['detail'] = cancelled ? '已取消全本拆解（已分析 $cnt 片）' : '全本切片分析完成（共更新 $cnt 片）';
            _ragJobs[jobId]!['book'] = book != null ? _ragBookToJson(book) : null;
            await _store.updateTask(
              jobId,
              status: cancelled ? 'cancelled' : 'done',
              progress: 100,
              detail: _ragJobs[jobId]!['detail'].toString(),
            );
          } catch (e) {
            _ragJobs[jobId]!['stage'] = 'error';
            _ragJobs[jobId]!['error'] = e.toString();
            _ragJobs[jobId]!['detail'] = '拆解失败: $e';
            await _store.updateTask(jobId, status: 'error', detail: _ragJobs[jobId]!['detail'].toString());
          }
        }());
        await BridgeHttp.sendJson(res, {'job_id': jobId, 'async': true});
        return true;
      }
      if (segs.length == 5 && segs[4] == 'promote-benchmark' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final projectId = (body['project_id'] as num?)?.toInt();
        final books = await _db.listRagBooks();
        final book = books.where((b) => b.id == bid).firstOrNull;
        if (book == null) {
          await BridgeHttp.sendError(res, 404, '参考书库书目不存在');
          return true;
        }
        final chunks = await _db.listBookChunks(bid, limit: 24);
        Map<String, dynamic> macro = {};
        if (book.bookReport.trim().isNotEmpty) {
          try {
            final dec = jsonDecode(book.bookReport);
            if (dec is Map) macro = Map<String, dynamic>.from(dec);
          } catch (_) {}
        }
        final styleLines = (macro['style_and_techniques'] ?? '')
            .toString()
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.length > 4)
            .take(6)
            .toList();
        final formulaLines = (macro['golden_three_chapters'] ?? macro['plot_and_pacing'] ?? '')
            .toString()
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.length > 4)
            .take(3)
            .toList();
        final reportObj = {
          'summary_verdict': (macro['story_overview'] ?? '源自本地参考书库《${book.title}》的节奏与文风标杆。').toString(),
          'style_dna_rules': styleLines,
          if (macro['scene_style_dna'] is Map) 'scene_style_dna': macro['scene_style_dna'],
          'reusable_formulas': formulaLines,
          'exemplars': chunks.take(8).map((c) => {
            'chapter_title': c.chapterTitle,
            'tags': c.tags,
            'summary': c.summary,
            'excerpt': c.content.length > 500 ? c.content.substring(0, 500) : c.content,
          }).toList(),
        };
        final now = _store.nowIso();
        await _db.upsertBookReportsFromCloud([
          {
            'book_key': 'local_rag:$bid',
            'platform': 'local_rag',
            'book_id': '$bid',
            'title': book.title,
            'author': book.author,
            'category': '本地书库精选',
            'synopsis': (macro['story_overview'] ?? '').toString(),
            'chapters_analyzed': chunks.length,
            'source_mode': 'local_rag_fulltext',
            'report_json': jsonEncode(reportObj),
            'status': 'done',
            'updated_at': now,
          }
        ]);
        final rep = await _db.findExistingBookReport(platform: 'local_rag', bookId: '$bid', title: book.title);
        final repId = rep?.id ?? 0;
        if (projectId != null && projectId > 0 && repId > 0) {
          final proj = await _db.getProject(projectId);
          if (proj != null) {
            await _db.updateProject(proj.copyWith(benchmarkReportId: repId, updatedAt: now));
          }
        }
        await BridgeHttp.sendJson(res, {
          'ok': true,
          'book_id': bid,
          'report_id': repId,
          'exemplars_count': chunks.take(8).length,
          'bound_project_id': (projectId != null && projectId > 0) ? projectId : null,
          'title': book.title,
        });
        return true;
      }
    }

    return false;
  }

  // ==================== /api/writer/* ====================
  Future<bool> _handleWriter(HttpRequest req, String path, List<String> segs) async {
    final m = req.method;
    final res = req.response;

    if (path == '/api/writer/de-ai-check' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      await BridgeHttp.sendJson(res, _formatDeAiReport((body['text'] ?? '').toString()));
      return true;
    }

    if (path == '/api/writer/compliance-check' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final enabled = body['enabled'] != false;
      final pid = (body['project_id'] as num?)?.toInt();
      String worldBible = '';
      final extraRules = <String>[];
      if (pid != null && pid > 0) {
        final proj = await _db.getProject(pid);
        worldBible = proj?.worldBible ?? '';
        final db = await _store.readyDb();
        final rows = await db.query(
          'entities',
          columns: ['description'],
          where: "project_id = ? AND name = '市场读者毒点避坑红线'",
          whereArgs: [pid],
          limit: 1,
        );
        for (final r in rows) {
          final desc = (r['description'] ?? '').toString().trim();
          if (desc.isNotEmpty) extraRules.add(desc);
        }
      }
      final rep = WebnovelEngine.runComplianceCheck(
        (body['text'] ?? '').toString(),
        enabled: enabled,
        worldBible: worldBible,
        extraRuleTexts: extraRules,
      );
      await BridgeHttp.sendJson(res, {
        'passed': rep.passed,
        'hit_count': rep.hits.length,
        'skipped': !enabled,
        'active_poison_rules': rep.activePoisonRules,
        'hits': rep.hits
            .map((h) => {
                  'line': h.line,
                  'match': h.match,
                  'category': h.category.isNotEmpty ? h.category : '平台合规',
                  'tip': h.tip,
                  'snippet': h.snippet.isNotEmpty ? h.snippet : h.match,
                })
            .toList(),
      });
      return true;
    }

    if (path == '/api/writer/platform-format' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final formatted = WebnovelEngine.formatWebnovelProse((body['text'] ?? '').toString());
      final rep = WebnovelEngine.runDeAiCheck(formatted);
      final paras = formatted.split('\n').where((l) => l.trim().isNotEmpty).length;
      await BridgeHttp.sendJson(res, {
        'platform': (body['platform'] ?? 'qidian').toString(),
        'formatted_text': formatted,
        'char_count': rep.totalChars,
        'paragraph_count': paras,
        'avg_sentence_len': rep.avgSentenceLen,
        'dialogue_ratio': rep.dialogueRatio,
      });
      return true;
    }

    // Streaming prose generation endpoints
    if ((path == '/api/writer/generate' ||
            path == '/api/writer/de-ai-rewrite' ||
            path == '/api/writer/slash-beat' ||
            path == '/api/writer/expand-beat') &&
        m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      BridgeHttp.prepareSse(res);
      try {
        List<Map<String, String>> msgs;
        int? maxTokens;
        int? targetWordsOut;
        double temperature = 0.78;
        double? frequencyPenalty;
        double? presencePenalty;
        if (path == '/api/writer/de-ai-rewrite') {
          msgs = [
            {
              'role': 'system',
              'content':
                  '你是职业网文去 AI 味精修编辑。保留原有全部剧情与人物称呼语气，消除心理播报、抽象叠词（无边/极致/深入骨髓）、叠用比喻（同句只留最准一个）、套壳神态、关联词复读与排比流水（一略一详合并，非面板清单融入动作对话），给连续光秃短对话穿插动作神态并合并“嗯/啊/是吗/然后呢”水词，把电报式碎句对话改回自然口语并柔化非关键背景的过度精确数字；慎用破折号、补全对话双引号与换人另起段、统一中文全角标点清理句中空格与装饰符号、修复碎段与半句乱分行，拆短超长段，结尾在完整句处定格在动作或台词上。直接输出精修后正文。',
            },
            {'role': 'user', 'content': '问题清单：${body['issues_summary'] ?? ''}\n\n原文：\n${body['text'] ?? ''}'},
          ];
          temperature = 0.55;
        } else if (path == '/api/writer/slash-beat') {
          final pid = (body['project_id'] as num?)?.toInt();
          final proj = (pid != null && pid > 0) ? await _db.getProject(pid) : null;
          final track = WebnovelEngine.resolveGenreTrack(proj?.genre ?? '');
          final preceding = WebnovelEngine.sliceBlockAlignedTail(
            (body['preceding_text'] ?? '').toString(),
            minKeep: 900,
            maxKeep: 1500,
          );
          final following = (body['following_text'] ?? '').toString();
          msgs = [
            {
              'role': 'system',
              'content':
                  '你是职业网文极速节拍写作助手。\n'
                  '根据光标处节拍指令无缝衔接上下文写出 150~350 字高质感正文（情绪落到具体动作与物件反馈，比喻只留最准一个、忌叠词/排比流水/光秃短对话堆砌/非面板清单罗列，全角双引号换人另起段不乱分行，禁心理播报与升华结尾；直接输出正文）。',
            },
            {
              'role': 'user',
              'content':
                  '${proj != null ? '【当前作品】《${proj.title}》（${proj.genre}）\n' : ''}'
                  '【赛道约束】${track['label']}。${track['craft_rule']}\n【前文】\n$preceding\n\n'
                  '【节拍指令】\n${body['beat_instruction'] ?? ''}'
                  '${following.trim().isNotEmpty ? '\n\n【后文衔接参考】\n${following.length > 400 ? following.substring(0, 400) : following}' : ''}',
            },
          ];
          maxTokens = 700;
        } else if (path == '/api/writer/expand-beat') {
          final pid = (body['project_id'] as num?)?.toInt();
          final proj = (pid != null && pid > 0) ? await _db.getProject(pid) : null;
          final track = WebnovelEngine.resolveGenreTrack(proj?.genre ?? '');
          final trackKey = (track['key'] ?? 'upgrade_thrill').toString();
          final trackExamples = WebnovelEngine.getTrackCraftExamples(trackKey);
          final beatObj = (body['beat'] is Map) ? Map<String, dynamic>.from(body['beat'] as Map) : <String, dynamic>{};
          final bw = (_asInt(beatObj['target_words']) ?? 700).clamp(220, 1400);
          maxTokens = max(500, (bw * 2.0).round());
          final ledgerText = (body['ledger_text'] ?? '').toString().trim();
          final ledgerBlock = ledgerText.isEmpty
              ? ''
              : '【主角数值与资产硬账本】\n${ledgerText.length > 700 ? ledgerText.substring(0, 700) : ledgerText}\n（严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词）\n';
          final writtenTail = (body['written_so_far'] ?? '').toString();
          final slicedTail = WebnovelEngine.sliceBlockAlignedTail(writtenTail, minKeep: 1000, maxKeep: 1600);
          final staticPrefix = StringBuffer();
          if (proj != null) {
            staticPrefix.writeln('【作品】《${proj.title}》（${proj.genre}）');
            if (proj.worldBible.trim().isNotEmpty) {
              final (wbSt, _) = WebnovelEngine.splitMarkdownStaticAndDynamic(
                proj.worldBible,
                '',
                staticMaxChars: 1200,
                dynamicMaxChars: 0,
                alwaysIncludeHints: const ['核心梗', '金手指', '力量体系', '刻度尺', '毒点避坑'],
              );
              if (wbSt.isNotEmpty) staticPrefix.writeln('【世界观核心设定】\n$wbSt');
            }
            if (proj.characterMatrix.trim().isNotEmpty) {
              final (cmSt, _) = WebnovelEngine.splitMarkdownStaticAndDynamic(
                proj.characterMatrix,
                '',
                staticMaxChars: 1000,
                dynamicMaxChars: 0,
                alwaysIncludeHints: const ['主角', '核心角色', '男主'],
              );
              if (cmSt.isNotEmpty) staticPrefix.writeln('【核心人物卡】\n$cmSt');
            }
          }
          msgs = [
            {
              'role': 'system',
              'content':
                  '你是职业网文白金主笔，每次只精写当前指定一拍正文。\n'
                  
                  '严格遵守本拍角色认知边界与脱敏止步线，绝不抢写后续节拍、重复上拍末尾已完成动作或无故复原已掉落/损坏/消耗物品；结尾必须是完整句（禁半句截断或乱分行），情绪转为动作与物件反馈，比喻只留最准一个、忌关联词复读与非面板清单罗列、短对话穿插动作神态、慎用破折号并统一全角双引号换人分段，禁心理播报与升华结尾，直接输出正文。',
            },
            {
              'role': 'user',
              'content':
                  '${trackExamples.isNotEmpty ? '【本赛道文风对标范例】\n${trackExamples.map((e) => '- $e').join('\n')}\n' : ''}'
                  '${staticPrefix.toString()}'
                  '$ledgerBlock'
                  '${slicedTail.isNotEmpty ? '【紧接前文末尾（禁复述已写句）】\n$slicedTail\n' : ''}'
                  '【赛道与段落硬规】赛道：${track['label']}。${track['craft_rule']}；单段不超过 ${(trackKey == 'brainhole_farming' || trackKey == 'urban_brainhole') ? 65 : 100} 字（${(trackKey == 'brainhole_farming' || trackKey == 'urban_brainhole') ? '1~3句短段约20~35字/段，转场用1~2句连贯动作/感官衔接，忌连排3段单分句碎行；若属脑洞演化赛道且涉及词条觉醒/变异/收益结算，须单独起行写简短【词条名：效果/代价】提示块，禁仅用比喻隐写' : '短中长错落约38~60字/段，大场面适度中段蓄势、交锋切短段'}）。\n【当前拍指令（目标约 $bw 字）】${jsonEncode(beatObj)}',
            },
          ];
        } else {
          final pid = (body['project_id'] as num?)?.toInt();
          final cid = (body['chapter_id'] as num?)?.toInt();
          final proj = pid != null ? await _db.getProject(pid) : null;
          final volMemories = pid != null ? await _db.listVolumeMemories(pid) : const <VolumeMemory>[];
          // Assemble L1 immediate previous chapters continuity for offline tablet/desktop bridge
          String prevSummaries = '';
          String prevChapterTail = '';
          final avoidPhrases = <String>[];
          final ignoreTerms = <String>[];
          if (proj != null) {
            if (proj.title.trim().length >= 2) ignoreTerms.add(proj.title.trim());
            for (final m in RegExp(r'(?:^|\n)\s*(?:[-*]|#{1,4})\s*\**([\u4e00-\u9fff]{2,5})\**\s*[（(：:|]').allMatches(proj.characterMatrix)) {
              final name = (m.group(1) ?? '').trim();
              if (name.length >= 2) ignoreTerms.add(name);
            }
          }
          int exampleSeed = 1;
          if (pid != null && pid > 0 && body['include_prev_memory'] != false) {
            final allChs = await _db.listChapters(pid);
            int? curNum;
            if (cid != null && cid > 0) {
              for (final c in allChs) {
                if (c.id == cid) {
                  curNum = c.chapterNum;
                  break;
                }
              }
            }
            exampleSeed = curNum ?? (allChs.isNotEmpty ? allChs.last.chapterNum + 1 : 1);
            final earlier = (curNum != null ? allChs.where((c) => c.chapterNum < curNum!) : allChs).toList()
              ..sort((a, b) => a.chapterNum.compareTo(b.chapterNum));
            if (earlier.isNotEmpty) {
              final recent3 = earlier.length > 3 ? earlier.sublist(earlier.length - 3) : earlier;
              prevSummaries = recent3
                  .where((c) => c.summary.trim().isNotEmpty)
                  .map((c) => '第${c.chapterNum}章《${c.title}》：${c.summary.trim()}')
                  .join('\n');
              final lastCh = earlier.last;
              if (lastCh.content.trim().isNotEmpty) {
                prevChapterTail = lastCh.content.trim();
                avoidPhrases.addAll(
                  WebnovelEngine.extractOverusedPhrasesLocal(lastCh.content, minCount: 3, maxItems: 5, ignoreTerms: ignoreTerms),
                );
              }
            }
          }
          final draftStr = (body['draft_text'] ?? '').toString();
          if (draftStr.trim().isNotEmpty) {
            for (final p in WebnovelEngine.extractOverusedPhrasesLocal(draftStr, minCount: 3, maxItems: 5, ignoreTerms: ignoreTerms)) {
              if (!avoidPhrases.contains(p)) avoidPhrases.add(p);
            }
          }
          final refIdsRaw = (body['reference_chunk_ids'] as List?) ?? const [];
          final refIds = refIdsRaw.whereType<num>().map((e) => e.toInt()).toList();
          final refChunks = refIds.isNotEmpty ? await _db.getRagChunksByIds(refIds) : const <RagChunk>[];
          final targetWords = ((body['target_words'] as num?)?.toInt() ?? 2000).clamp(300, 5000);
          targetWordsOut = targetWords;
          maxTokens = max(400, min(16000, (targetWords * 1.8).round()));
          final styleScene = (body['style_scene'] ?? 'auto').toString();
          final outline = (body['chapter_outline'] ?? '').toString();
          final instruction = (body['instruction'] ?? '').toString();
          final effScene = styleScene == 'auto' ? WebnovelEngine.inferStyleScene('$outline\n$instruction') : styleScene;
          final sampling = WebnovelEngine.getSceneSamplingParams(effScene);
          temperature = sampling['temperature'] ?? 0.78;
          frequencyPenalty = sampling['frequency_penalty'];
          presencePenalty = sampling['presence_penalty'];
          msgs = WebnovelEngine.buildWriterMessages(
            project: proj,
            platformStyle: PlatformStyle.values.firstWhere(
              (ps) => ps.key == (body['platform_style'] ?? 'qidian_classic'),
              orElse: () => PlatformStyle.qidianClassic,
            ),
            mode: (body['mode'] ?? 'expand_outline').toString(),
            chapterOutline: outline,
            draftText: draftStr,
            instruction: instruction,
            targetWords: targetWords,
            includeWorldBible: body['include_world_bible'] != false,
            includeCharacters: body['include_characters'] != false,
            includeStyleFingerprint: body['include_style_fingerprint'] != false,
            styleScene: styleScene,
            referenceChunks: refChunks,
            volumeMemories: volMemories,
            prevSummaries: prevSummaries,
            prevChapterTail: prevChapterTail,
            avoidPhrases: avoidPhrases.take(8).toList(),
            exampleSeed: exampleSeed,
          );
        }

        final streamWriterScene = switch (path) {
          '/api/writer/de-ai-rewrite' => 'writer.de_ai_rewrite',
          '/api/writer/slash-beat' => 'writer.slash_beat',
          '/api/writer/expand-beat' => 'writer.expand_beat',
          _ => switch ((body['mode'] ?? 'expand_outline').toString()) {
              'expand_outline' => 'writer.generate_expand_outline',
              'continue' => 'writer.generate_continue',
              'beat_sheet' => 'writer.generate_beat_sheet',
              'rewrite' => 'writer.generate_rewrite',
              _ => 'writer.generate',
            },
        };
        final buf = StringBuffer();
        await for (final tok in _llm.streamChatCompletion(
          settings,
          msgs,
          tier: 'writer',
          temperature: temperature,
          maxTokens: maxTokens,
          frequencyPenalty: frequencyPenalty,
          presencePenalty: presencePenalty,
          scene: streamWriterScene,
          sceneDetail: (body['mode'] ?? path.split('/').last).toString(),
        )) {
          buf.write(tok);
          await BridgeHttp.sendSseEvent(res, {'type': 'token', 'content': tok});
        }
        final finalText = WebnovelEngine.breakLongParagraphs(buf.toString());
        final actualChars = WebnovelEngine.countCleanChars(finalText);
        await BridgeHttp.sendSseEvent(res, {
          'type': 'done',
          'content': finalText,
          'actual_chars': actualChars,
          if (targetWordsOut != null) 'target_words': targetWordsOut,
        });
      } catch (e) {
        await BridgeHttp.sendSseEvent(res, {'type': 'error', 'detail': e.toString().replaceFirst('Exception: ', '')});
      }
      await res.close();
      return true;
    }

    if (path == '/api/writer/inline-action' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final act = (body['action'] ?? 'expand_detail').toString();
      final sel = (body['selected_text'] ?? '').toString();
      final selLen = sel.trim().length;
      final actionPrompts = <String, String>{
        'expand_detail': '请对【选中片段】进行自然流畅的场景交互与剧情张力扩写（约原长 1.8~2.5 倍）：把情绪转化为干脆动作、带神态衔接的台词交锋与剧情推进，严禁硬塞反复端茶/前踏半寸等微距凑字动作、叠用比喻、非面板参数清单、连续光秃短对话或非关键背景的精确数字，保持全角标点不乱分行，杜绝 AI 味套壳词；严格控制字数上限，短选区不发散注水。',
        'add_reaction': '请在【选中片段】之后或之中自然融入一段【配角震惊反应链】（由轻视→诧异→震撼→台词或动作反馈），切忌使用“倒吸一口凉气/全场哗然”等工具人模板及排比流水短句；严格控制字数上限，避免凑字注水或过度发散。',
        'shorten_pace': '请对【选中片段】进行极致精简与提速（缩短为原长 50%~70%）：砍掉多余形容词、叠用比喻、水词与心理废话，保留最准画面与强动词。',
        'rewrite_variants': '请保留【选中片段】的核心剧情信息，用完全不同的叙事切入点重写本段，避免关联词复读、句式排比与剧本式念台词。',
        'check_conflict': '请核对【选中片段】是否与【动态世界书设定】或上下文逻辑冲突（战力/人设/信息差），直接输出简洁的核查结论与修改建议。',
      };
      final actPrompt = actionPrompts[act] ?? actionPrompts['rewrite_variants']!;
      String lengthHint = '';
      if (act == 'expand_detail' && selLen > 0) {
        final lo = (selLen * 1.8).round() > selLen + 20 ? (selLen * 1.8).round() : selLen + 20;
        final hi = (selLen * 2.5).round() > lo + 20 ? (selLen * 2.5).round() : lo + 20;
        lengthHint = '\n字数目标：约 $lo~$hi 字（严禁超长发散）。';
      } else if (act == 'add_reaction' && selLen > 0) {
        final lo = (selLen * 1.4).round() > selLen + 80 ? (selLen * 1.4).round() : selLen + 80;
        final rawHi = (selLen * 2.2).round() < selLen + 220 ? (selLen * 2.2).round() : selLen + 220;
        final hi = rawHi > lo + 40 ? rawHi : lo + 40;
        lengthHint = '\n字数目标：约 $lo~$hi 字（紧凑反应链，严禁超长发散）。';
      } else if (act == 'shorten_pace' && selLen > 0) {
        final lo = (selLen * 0.5).round() > 12 ? (selLen * 0.5).round() : 12;
        final hi = (selLen * 0.7).round() > lo + 8 ? (selLen * 0.7).round() : lo + 8;
        lengthHint = '\n字数目标：约 $lo~$hi 字（紧致短句，保留核心事实/伤势/数值，严禁丢设定）。';
      }
      final systemPrompt = act == 'check_conflict'
          ? '你是 Cursor/Sudowrite 级别的男频网文行内精修助手。直接输出核查结论。'
          : '你是 Cursor/Sudowrite 级别的男频网文行内精修助手。直接输出替换后的正文文本，不要输出任何前言、解释或引号。输出必须且只能是选中片段的替换文本，长度按任务指令控制，不要输出未选中部分。';
      final out = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': systemPrompt},
          {'role': 'user', 'content': '【任务指令】$actPrompt$lengthHint\n指令：${body['instruction'] ?? ''}\n【选中片段】\n$sel'},
        ],
        tier: 'writer',
        temperature: 0.7,
        scene: 'writer.inline_action',
        sceneDetail: act,
      );
      await BridgeHttp.sendJson(res, {'variants': [out.trim()], 'action': act});
      return true;
    }

    if (path == '/api/writer/ghost-complete' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final tail = WebnovelEngine.sliceBlockAlignedTail(
        (body['preceding_text'] ?? '').toString(),
        minKeep: 800,
        maxKeep: 1400,
      );
      final out = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': '请顺着末尾无缝续写 1~2 句网文正文，只输出续写部分。'},
          {'role': 'user', 'content': tail},
        ],
        tier: 'fast',
        temperature: 0.7,
        scene: 'writer.ghost_complete',
      );
      await BridgeHttp.sendJson(res, {'suggestion': out.trim()});
      return true;
    }

    if (path == '/api/writer/plan-beats' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final pid = (body['project_id'] as num?)?.toInt();
      final proj = (pid != null && pid > 0) ? await _db.getProject(pid) : null;
      final track = WebnovelEngine.resolveGenreTrack(proj?.genre ?? '');
      final draftText = (body['draft_text'] ?? '').toString().trim();
      final alignedDraft = draftText.isNotEmpty
          ? WebnovelEngine.sliceBlockAlignedTail(draftText, minKeep: 600, maxKeep: 1000)
          : '';
      final draftNote = alignedDraft.isNotEmpty
          ? '\n【本章已写正文末尾（严禁重复规划！第1拍必须紧接此处往下推）】\n$alignedDraft'
          : '';
      final staticPrefix = StringBuffer();
      if (proj != null) {
        staticPrefix.writeln('【当前作品】《${proj.title}》（${proj.genre}）');
        if (proj.worldBible.trim().isNotEmpty) {
          final (wbSt, _) = WebnovelEngine.splitMarkdownStaticAndDynamic(
            proj.worldBible,
            '',
            staticMaxChars: 1400,
            dynamicMaxChars: 0,
            alwaysIncludeHints: const ['核心梗', '金手指', '力量体系', '刻度尺', '毒点避坑'],
          );
          if (wbSt.isNotEmpty) staticPrefix.writeln('【世界观核心设定】\n$wbSt');
        }
        if (proj.characterMatrix.trim().isNotEmpty) {
          final (cmSt, _) = WebnovelEngine.splitMarkdownStaticAndDynamic(
            proj.characterMatrix,
            '',
            staticMaxChars: 1200,
            dynamicMaxChars: 0,
            alwaysIncludeHints: const ['主角', '核心角色', '男主'],
          );
          if (cmSt.isNotEmpty) staticPrefix.writeln('【核心人物卡】\n$cmSt');
        }
      }
      final cid = (body['chapter_id'] as num?)?.toInt() ?? 0;
      final settings = await _db.getSettings();
      final raw = await _runTrackedTask(
        taskType: 'plan_beats',
        title: '导演分镜规划${proj != null ? '：《${proj.title}》' : ''}',
        detail: 'T1 架构模型正在拆分脱敏分镜拍...',
        doneDetail: '导演分镜规划已完成并存档',
        body: () => _llm.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '你是职业网文总导演兼分镜编剧。\n'
                  '请将本章整合拆分为 3~4 个完整大场次拍（650~900 字/拍，减少碎片化切镜），第1拍直入核心看点、详略得当，每拍含角色认知边界与脱敏止步线（绝不剧透下拍反转），严格输出合法 JSON：'
                  '{"chapter_hook_goal":"章末钩子","beats":[{"beat_no":1,"scene_type":"battle|dialogue|thrill|daily|suspense|scene","pov_character":"主角名","emotion_level":5,"goal":"本拍核心目标","character_knowledge":{"protagonist_knows":"此刻已知","protagonist_blind":"此刻未知","others_misjudge":"配角误判"},"exit_handoff":"脱敏止步线","do_not_touch":"负向禁区","action_anchors":"关键事件节点","dialogue_tone":"台词意图","target_words":750}]}',
            },
            {
              'role': 'user',
              'content':
                  '${staticPrefix.toString()}【赛道约束】${track['label']}。${track['craft_rule']}\n【本章细纲】${body['chapter_outline'] ?? ''}$draftNote\n【作者指令】${body['instruction'] ?? ''}',
            },
          ],
          tier: 'architect',
          temperature: 0.45,
          scene: 'writer.plan_beats',
        ),
      );
      final obj = BridgeHttp.extractJsonObject(raw);
      final hookGoal = (obj['chapter_hook_goal'] ?? '').toString();
      final beatsList = (obj['beats'] as List?) ?? const [];
      try {
        await _db.saveAiHistory(
          kind: 'director_beats',
          content: {'chapter_hook_goal': hookGoal, 'beats': beatsList},
          title: '分镜规划 · ${beatsList.length} 拍',
          projectId: pid ?? 0,
          chapterId: cid,
        );
      } catch (_) {}
      await BridgeHttp.sendJson(res, {
        'chapter_hook_goal': hookGoal,
        'beats': beatsList,
        'triggered_entities': const <String>[],
      });
      return true;
    }

    if (path == '/api/writer/dialogue-theater' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final pid = (body['project_id'] as num?)?.toInt();
      final cid = (body['chapter_id'] as num?)?.toInt() ?? 0;
      final chars = ((body['characters'] as List?) ?? const []).map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList();
      final conflictSetup = (body['conflict_setup'] ?? '').toString().trim();
      final hiddenGap = (body['hidden_info_gap'] ?? '').toString().trim();
      final turns = ((body['turns'] as num?)?.toInt() ?? 8).clamp(2, 24);
      final tone = (body['tone'] ?? '悬疑机锋').toString().trim();
      String charMatrix = '';
      if (pid != null && pid > 0) {
        final proj = await _db.getProject(pid);
        if (proj != null && proj.characterMatrix.trim().isNotEmpty) {
          charMatrix = proj.characterMatrix.length > 2200 ? proj.characterMatrix.substring(0, 2200) : proj.characterMatrix;
        }
      }
      final settings = await _db.getSettings();
      final raw = await _runTrackedTask(
        taskType: 'dialogue_theater',
        title: '小黑屋对话飙戏：${chars.join('、')}',
        detail: '正在演练 $turns 轮对手戏...',
        doneDetail: '飙戏成稿已生成并存档',
        body: () => _llm.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '你是顶级网文群像编剧，正在「小黑屋对话飙戏沙盒」中演练高质量对手戏。\n'
                  '要求：\n'
                  '1. 严格区分角色语言风格、语气节奏、身份称呼与潜台词（一般人物勿强加固定口头禅）；\n'
                  '2. 长短句结合、由对话意图与立场交锋推进场面：在合适轮次穿插贴合处境的神态、动作或场景细节，合并“嗯/啊/是吗/然后呢”纯过渡水词，避免连续光秃念剧本式短对话；严禁每轮机械强加重复手部小动作，砍掉无意义的“他冷笑道”；\n'
                  '3. 严格遵守信息差：不知道底牌的角色只能按自己的误判试探与施压；\n'
                  '4. 全用中文全角双引号且换人说话必另起一段，慎用破折号；直接输出可直接拼入小说正文的高质感对话段落，不要加剧本式角色冒号前缀。',
            },
            {
              'role': 'user',
              'content':
                  '【参演角色】${chars.isEmpty ? '主角、核心对手' : chars.join('、')}\n'
                  '【本场冲突与场景】$conflictSetup\n'
                  '【信息差与盲区】${hiddenGap.isNotEmpty ? hiddenGap : '各方互相试探，主角藏着未亮出的底牌'}\n'
                  '【交锋基调与轮数】$tone（约 $turns 轮来回交锋）'
                  '${charMatrix.isNotEmpty ? '\n\n【人物卡参考】\n$charMatrix' : ''}',
            },
          ],
          tier: 'writer',
          temperature: 0.82,
          scene: 'writer.dialogue_theater',
          sceneDetail: chars.join('、'),
        ),
      );
      final clean = ThinkTagStreamFilter.stripAll(raw).trim();
      final rep = WebnovelEngine.runDeAiCheck(clean);
      final dialogResp = {
        'dialogue_text': clean,
        'de_ai_score': rep.score,
        'style_metrics': {
          'avg_sentence_len': rep.avgSentenceLen,
          'sentence_len_std': rep.sentenceLenStd,
          'short_para_ratio': rep.shortParaRatio,
          'dialogue_ratio': rep.dialogueRatio,
        },
      };
      try {
        await _db.saveAiHistory(
          kind: 'dialogue_theater',
          content: {
            ...dialogResp,
            'characters': chars,
            'conflict_setup': conflictSetup,
            'hidden_info_gap': hiddenGap,
            'tone': tone,
            'turns': turns,
          },
          title: '${chars.join('、')} · $tone',
          projectId: pid ?? 0,
          chapterId: cid,
        );
      } catch (_) {}
      await BridgeHttp.sendJson(res, dialogResp);
      return true;
    }

    if (path == '/api/writer/beat-variants' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final pid = (body['project_id'] as num?)?.toInt();
      final proj = (pid != null && pid > 0) ? await _db.getProject(pid) : null;
      final beat = body['beat'] is Map ? Map<String, dynamic>.from(body['beat'] as Map) : <String, dynamic>{};
      final beatIdx = (body['beat_index'] as num?)?.toInt() ?? 1;
      final totalBeats = (body['total_beats'] as num?)?.toInt() ?? 4;
      final writtenSoFar = (body['written_so_far'] ?? '').toString();
      final pastSummary = ((body['past_beats_summary'] as List?) ?? const []).map((e) => e.toString()).join('\n');
      final platformStyle = (body['platform_style'] ?? 'qidian_hardcore').toString();
      final variantCount = ((body['variant_count'] as num?)?.toInt() ?? 2).clamp(1, 3);
      final settings = await _db.getSettings();
      final angles = [
        ('冷峻压迫版', '切入角度：极致克制冷峻、短句爆破、用沉默与细微物件声响制造高压压迫感。', 0.72),
        ('强爽爆发版', '切入角度：情绪释放拉满、先抑后扬信息差猛烈反杀、强化旁观者真实动作震惊链。', 0.84),
        ('悬疑暗涌版', '切入角度：感官细节与潜台词拉扯、表面不动声色暗中埋刺、结尾留强悬念定格。', 0.78),
      ].take(variantCount).toList();

      final futures = angles.map((a) async {
        final (label, angleNote, temp) = a;
        final goal = (beat['goal'] ?? '').toString();
        final conflict = (beat['conflict'] ?? '').toString();
        final targetWords = _asInt(beat['target_words']) ?? 600;
        final tailCtx = writtenSoFar.length > 1500 ? writtenSoFar.substring(writtenSoFar.length - 1500) : writtenSoFar;
        final track = WebnovelEngine.resolveGenreTrack(proj?.genre ?? '');
        final raw = await _llm.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content': '你是职业网文白金作家，正在进行高质量分拍正文扩写。\n情绪必须落到具体动作、生理反应与物件反馈，比喻只留最准一个、忌叠词/关联词复读/排比短句/非面板清单罗列/光秃短对话堆砌，全角双引号换人另起段不乱分行，禁心理播报与升华尾巴，严格按 user 指定的字数与视角要求直接输出正文。',
            },
            {
              'role': 'user',
              'content':
                  '${proj != null ? '【作品】《${proj.title}》\n' : ''}'
                  '【赛道与风格】赛道：${track['label']} | 风格：$platformStyle | 第 $beatIdx/$totalBeats 拍 | 目标约 $targetWords 字\n【技法约束】${track['craft_rule']} $angleNote\n【本拍目标】$goal\n'
                  '${conflict.isNotEmpty ? '【核心冲突】$conflict\n' : ''}'
                  '${pastSummary.isNotEmpty ? '【前拍推进】\n$pastSummary\n' : ''}'
                  '${tailCtx.isNotEmpty ? '【紧接前文】\n$tailCtx\n' : ''}'
                  '请直接输出这一拍的正文版本（$label）：',
            },
          ],
          tier: 'writer',
          temperature: temp,
          scene: 'writer.beat_variants',
          sceneDetail: label,
        );
        final clean = ThinkTagStreamFilter.stripAll(raw).trim();
        final rep = WebnovelEngine.runDeAiCheck(clean);
        return {
          'label': label,
          'content': clean,
          'de_ai_score': rep.score,
          'style_metrics': {
            'avg_sentence_len': rep.avgSentenceLen,
            'sentence_len_std': rep.sentenceLenStd,
            'short_para_ratio': rep.shortParaRatio,
            'dialogue_ratio': rep.dialogueRatio,
          },
          'char_count': rep.totalChars,
        };
      });
      final variants = await Future.wait(futures);
      variants.sort((a, b) => ((b['de_ai_score'] as int) - (a['de_ai_score'] as int)));
      await BridgeHttp.sendJson(res, {'variants': variants});
      return true;
    }

    if (path == '/api/writer/director-refine' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final pid = (body['project_id'] as num?)?.toInt();
      final text = (body['text'] ?? '').toString();
      final autoPatch = body['auto_patch'] != false;
      final proj = (pid != null && pid > 0) ? await _db.getProject(pid) : null;
      final preDeAi = WebnovelEngine.runDeAiCheck(text);
      final settings = await _db.getSettings();
      final excerpt = text.length > 4400 ? text.substring(0, 4400) : text;
      final wbHint = (proj?.worldBible ?? '').length > 1200 ? proj!.worldBible.substring(0, 1200) : (proj?.worldBible ?? '');
      final cmHint = (proj?.characterMatrix ?? '').length > 1000 ? proj!.characterMatrix.substring(0, 1000) : (proj?.characterMatrix ?? '');
      final cid = (body['chapter_id'] as num?)?.toInt() ?? 0;
      final track = WebnovelEngine.resolveGenreTrack(proj?.genre ?? '');
      final raw = await _runTrackedTask(
        taskType: 'director_refine',
        title: '导演多智能体审稿精修${proj != null ? '：《${proj.title}》' : ''}',
        detail: '正在执行三席审稿并生成局部精修补丁...',
        doneDetail: '导演审稿报告已生成并存档',
        body: () => _llm.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '你是三席位联合职业网文审稿总监（一致性审计官 + 试读评审团 + 声纹督察）。\n'
                  '【客观评分铁律】：严禁无脑吹捧，也严禁为了压分硬凑莫须有的毒点！逻辑严密、节奏流畅且无明显 AI 味的优质稿可直接给 85~95 分放行（patches 留空）；有真实硬伤或套壳词、叠用比喻、关联词复读/排比短句、光秃短对话堆砌或破折号/缺引号/乱分行排版问题再给精准局部替换补丁。严格返回 JSON 对象：\n'
                  '{"scores":{"logic":82,"thrill":82,"craft":82,"retention":82,"voice":82},'
                  '"critic_issues":[{"severity":"high|medium","detail":"具体问题","fix":"修改方向"}],'
                  '"reader_comments":[{"persona":"老白追更党","score":82,"comment":"点评"},{"persona":"细节考据党","score":82,"comment":"点评"},{"persona":"试读编辑","score":82,"comment":"点评"}],'
                  '"ooc_warnings":[{"character":"角色名","line":"台词片段","reason":"违和原因"}],'
                  '"patches":[{"issue_type":"logic|ooc|pacing|de_ai","original_excerpt":"原文中一字不差的原句或原段","revised_excerpt":"精修后文本","reason":"15字内原因"}]}',
            },
            {
              'role': 'user',
              'content':
                  '【赛道】${track['label']}\n客观体检：网感分 ${preDeAi.score}/100，均句 ${preDeAi.avgSentenceLen}字，短段比例 ${(preDeAi.shortParaRatio * 100).round()}%。\n'
                  '${wbHint.isNotEmpty ? '【世界观约束】\n$wbHint\n' : ''}'
                  '${cmHint.isNotEmpty ? '【人物卡约束】\n$cmHint\n' : ''}'
                  '【待审正文】\n$excerpt',
            },
          ],
          tier: 'writer',
          temperature: 0.35,
          scene: 'director.surgical_patch',
          sceneDetail: proj != null ? '《${proj.title}》三席审稿' : '三席审稿',
        ),
      );
      final parsed = BridgeHttp.extractJsonObject(raw);
      final rawScores = parsed['scores'] is Map ? Map<String, dynamic>.from(parsed['scores'] as Map) : <String, dynamic>{};
      int clampScore(Object? v) => (_asInt(v) ?? preDeAi.score).clamp(0, 100);
      final scores = {
        'logic': clampScore(rawScores['logic']),
        'thrill': clampScore(rawScores['thrill']),
        'craft': clampScore(rawScores['craft']),
        'retention': clampScore(rawScores['retention']),
        'voice': clampScore(rawScores['voice']),
      };
      final criticIssues = (parsed['critic_issues'] as List?) ?? const [];
      final readerComments = (parsed['reader_comments'] as List?) ?? const [];
      final oocWarnings = (parsed['ooc_warnings'] as List?) ?? const [];
      final rawPatches = (parsed['patches'] as List?) ?? const [];
      final minScore = scores.values.reduce((a, b) => a < b ? a : b);
      final needsPatch = minScore < 78 || preDeAi.score < 75 || criticIssues.isNotEmpty;
      String patchedText = '';
      final surgicalPatches = <Map<String, dynamic>>[];
      if (autoPatch && rawPatches.isNotEmpty) {
        var working = text;
        int patchId = 1;
        for (final p in rawPatches) {
          if (p is! Map) continue;
          final orig = (p['original_excerpt'] ?? '').toString();
          final rev = (p['revised_excerpt'] ?? '').toString();
          if (orig.trim().length < 4 || rev.trim().isEmpty || !working.contains(orig)) continue;
          working = working.replaceFirst(orig, rev);
          surgicalPatches.add({
            'id': patchId++,
            'issue_type': (p['issue_type'] ?? 'de_ai').toString(),
            'original_excerpt': orig,
            'revised_excerpt': rev,
            'reason': (p['reason'] ?? '').toString(),
            'match_tier': 'exact',
            'applied': true,
          });
        }
        if (surgicalPatches.isNotEmpty && working.length >= (text.length * 0.72).round()) {
          patchedText = working;
        }
      }
      final afterDeAi = patchedText.isNotEmpty ? WebnovelEngine.runDeAiCheck(patchedText) : preDeAi;
      final dirPayload = {
        'scores': scores,
        'audited_segments': 1,
        'style_diagnostics': {
          'de_ai_score': preDeAi.score,
          'style_metrics': {
            'avg_sentence_len': preDeAi.avgSentenceLen,
            'sentence_len_std': preDeAi.sentenceLenStd,
            'short_para_ratio': preDeAi.shortParaRatio,
            'dialogue_ratio': preDeAi.dialogueRatio,
          },
          'structural_warnings': preDeAi.structuralWarnings,
        },
        'critic_issues': criticIssues,
        'reader_comments': readerComments,
        'ooc_warnings': oocWarnings,
        'degraded_agents': const <String>[],
        'needs_patch': needsPatch,
        'patched_text': patchedText,
        'surgical_patches': surgicalPatches,
        'post_patch_verification': {
          'before_de_ai_score': preDeAi.score,
          'after_de_ai_score': afterDeAi.score,
          'score_delta': afterDeAi.score - preDeAi.score,
          'verified': true,
          'warning': '',
        },
      };
      try {
        await _db.saveAiHistory(
          kind: 'director_report',
          content: dirPayload,
          title: '导演审稿 · 逻辑${scores['logic']} / 爽点${scores['thrill']} / 质感${scores['craft']}',
          projectId: pid ?? 0,
          chapterId: cid,
        );
      } catch (_) {}
      await BridgeHttp.sendJson(res, dirPayload);
      return true;
    }

    return false;
  }

  Map<String, dynamic> _formatDeAiReport(String text) {
    final rep = WebnovelEngine.runDeAiCheck(text);
    final nonEmpty = text.split('\n').where((l) => l.trim().isNotEmpty).length;
    return {
      'total_chars': rep.totalChars,
      'non_empty_paragraphs': nonEmpty,
      'score': rep.score,
      'total_hit_count': rep.hits.length,
      'blacklist_hits': rep.hits
          .map((h) => {'line': h.line, 'match': h.match, 'count': 1, 'tip': h.tip, 'snippet': h.match})
          .toList(),
      'psych_tell_hits': <dynamic>[],
      'long_paragraphs': <dynamic>[],
      'ending_warnings': <String>[],
      'structural_warnings': rep.structuralWarnings,
      'style_metrics': {
        'avg_sentence_len': rep.avgSentenceLen,
        'sentence_len_std': rep.sentenceLenStd,
        'short_para_ratio': rep.shortParaRatio,
        'dialogue_ratio': rep.dialogueRatio,
      },
    };
  }

  List<dynamic> _tryDecodeList(Object? raw) {
    try {
      final d = jsonDecode((raw ?? '[]').toString());
      if (d is List) return d;
    } catch (_) {}
    return const [];
  }

  Map<String, dynamic> _tryDecodeMap(Object? raw) {
    try {
      final d = jsonDecode((raw ?? '{}').toString());
      if (d is Map) return Map<String, dynamic>.from(d);
    } catch (_) {}
    return const {};
  }


  static const String fuseBooksSystemPrompt =
      '你是起点/番茄金牌策划编辑，擅长「七分八股三分创新」的多书结构化杂交选题。\n1. 赛道解耦：允许种田发育/悬疑推理/情感日常/权谋博弈/脑洞等多元节奏，严禁向非打脸赛道强行套用打脸、装逼或系统面板公式。\n2. 结构化化学反应（拒绝A设定+B背景生硬拼贴）：须写清主骨架来源、金手指/核心机制的代价与上限约束、融合后新增的原创矛盾，以及黄金三章的关键节拍与毒点规避。\n3. 原创去重/严禁照搬（红线）：只允许融合参考书的抽象机制、节奏周期、情绪引擎与冲突模型，严禁照搬或沿用任何参考书的主角名、配角名、势力/宗门/家族名、地名、标志性道具/功法名或 1:1 桥段/人物关系；所有新书命名与设定必须独立原创，若发现撞名或过度相似须主动改写并在 risk_audit 中标注。\n4. 严禁捏造留存率、追读率、均订、榜首数据等虚构商业指标；viability_score 须客观分布在 60-95 区间。\n严格输出合法 JSON：{"proposals":[{"title":"书名","genre":"题材流派","logline":"一句话核心卖点","goldfinger":"核心机制/金手指（含规则、代价与上限约束）","conflict":"核心人物关系、新增原创矛盾与黄金三章钩子","fusion_notes":"融合拆解（主骨架来源 + 借用机制 + 新增化学反应 + 黄金三章关键节拍 + 毒点避坑）","viability_score":82,"risk_audit":"潜在题材冲突排雷、原创去重核查与中后期崩盘预防建议"}]}';

  static const String fusionRefineSystemPrompt =
      '你是起点/番茄金牌策划编辑。请在作者已有多本融合立项方案的基础上，严格按照作者的新要求进行定向二次迭代优化。\n核心约束：赛道解耦（勿向非打脸题材强塞打脸/装逼/系统公式）；金手指/机制须保留代价与上限约束；原创去重/严禁照搬（红线）：只允许保留参考书的抽象机制、节奏周期、情绪引擎与冲突模型，严禁照搬或沿用任何参考书的主角名、配角名、势力/宗门/家族名、地名、标志性道具/功法名或 1:1 桥段/人物关系，若原方案残留任何参考书专名或近似设定须主动改写并在 risk_audit 中明确标出；严禁捏造留存率/追读率/均订等虚构商业指标；返回与输入数量完全一致的方案数，并保留/更新 viability_score（60-95 客观区间）与 risk_audit。\n严格输出合法 JSON：{"proposals":[{"title":"书名","genre":"题材流派","logline":"一句话核心卖点","goldfinger":"核心机制/金手指（含代价与上限约束）","conflict":"核心人物关系、原创矛盾与黄金三章钩子","fusion_notes":"融合拆解（保留并更新融合元素、三章关键节拍与本次微调亮点）","viability_score":82,"risk_audit":"潜在题材冲突排雷、原创去重核查与中后期崩盘预防建议"}]}';

  static String _clipFusionText(String s, int maxLen) =>
      s.length > maxLen ? s.substring(0, maxLen) : s;

  static List<String> extractFusionReportLines(String reportJson) {
    if (reportJson.trim().isEmpty) return [];
    try {
      final dec = jsonDecode(reportJson);
      if (dec is! Map) return [];
      final lines = <String>[];
      final verdict = (dec['summary_verdict'] ?? '').toString().trim();
      if (verdict.isNotEmpty) lines.add('核心商业判断：${_clipFusionText(verdict, 220)}');
      final pkg = dec['commercial_packaging'];
      if (pkg is Map) {
        final ll = _clipFusionText((pkg['logline'] ?? '').toString().trim(), 140);
        final gg = (pkg['goldfinger_grade'] ?? '').toString().trim();
        final gl = _clipFusionText((pkg['goldfinger_loop'] ?? '').toString().trim(), 220);
        if (ll.isNotEmpty || gl.isNotEmpty) lines.add('卖点与金手指：$ll | $gg $gl');
      }
      final wc = dec['world_and_characters'];
      if (wc is Map) {
        final pr = _clipFusionText((wc['protagonist_profile'] ?? '').toString().trim(), 160);
        final wh = _clipFusionText((wc['world_hook'] ?? '').toString().trim(), 160);
        if (pr.isNotEmpty) lines.add('原型参考（仅抽象功能，禁照搬姓名/原设定）：$pr');
        if (wh.isNotEmpty) lines.add('世界框架参考（仅抽象层级与约束，禁照搬专名/地图）：$wh');
      }
      final pc = dec['pacing_and_expectation'];
      if (pc is Map) {
        final cy = _clipFusionText((pc['climax_cycle'] ?? '').toString().trim(), 180);
        if (cy.isNotEmpty) lines.add('节奏周期：$cy');
      }
      final fm = dec['reusable_formulas'];
      if (fm is List && fm.isNotEmpty) {
        final items = fm.take(3).map((e) => _clipFusionText(e.toString().trim(), 120)).where((e) => e.isNotEmpty).toList();
        if (items.isNotEmpty) lines.add('可复用公式：${items.join('；')}');
      }
      final rfa = dec['reader_feedback_audit'];
      if (rfa is Map && rfa['poison_points'] is List) {
        final pp = <String>[];
        for (final item in (rfa['poison_points'] as List).take(4)) {
          final txt = item is Map ? (item['issue'] ?? item['desc'] ?? item['title'] ?? '').toString().trim() : item.toString().trim();
          if (txt.isNotEmpty) pp.add(_clipFusionText(txt, 90));
        }
        if (pp.isNotEmpty) lines.add('读者毒点避坑：${pp.join('；')}');
      }
      return lines;
    } catch (_) {
      return [];
    }
  }
}

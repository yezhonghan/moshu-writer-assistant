import 'dart:convert';
import 'dart:io';
import 'dart:math';
import '../models/app_models.dart';
import 'bridge_http_helpers.dart';
import 'desktop_bridge_store.dart';
import 'llm_client_service.dart';
import 'local_db_service.dart';
import 'object_storage_service.dart';
import 'storage_export_service.dart';
import 'webnovel_engine.dart';

/// Handles `/api/projects/*`, `/api/rag/*`, and `/api/writer/*` offline on Android
/// backed by local SQLite, [LlmClientService], [WebnovelEngine], and [ObjectStorageService].
class BridgeProjectsRagHandler {
  final _db = LocalDbService.instance;
  final _store = DesktopBridgeStore.instance;
  final _llm = LlmClientService.instance;
  final _obj = ObjectStorageService.instance;
  final _storage = StorageExportService.instance;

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

    if (path == '/api/projects' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final now = _store.nowIso();
      final created = await _db.createProject(NovelProject(
        title: (body['title'] ?? '未命名新书').toString(),
        genre: (body['genre'] ?? '玄幻').toString(),
        logline: (body['logline'] ?? '').toString(),
        outlineStyle: (body['outline_style'] ?? 'chronicle').toString(),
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
      final msgs = <Map<String, String>>[
        {
          'role': 'system',
          'content': '你是金牌网文策划编辑，引导作者打磨书名、卖点、世界观、人物网与黄金三章。回复精炼有条理。',
        },
        for (final turn in (body['messages'] as List?) ?? const [])
          if (turn is Map) {'role': (turn['role'] ?? 'user').toString(), 'content': (turn['content'] ?? '').toString()},
      ];
      final reply = await _llm.chatCompletion(settings, msgs, tier: 'architect', temperature: 0.75);
      await BridgeHttp.sendJson(res, {'reply': reply});
      return true;
    }
    if (path == '/api/projects/architect-commit' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final transcript = ((body['messages'] as List?) ?? const [])
          .whereType<Map>()
          .map((t) => '${t['role'] == 'user' ? '作者' : '策划'}：${t['content']}')
          .join('\n\n');
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '将立项对话整理为合法 JSON：{"title":"书名","genre":"流派","logline":"卖点","world_bible":"世界观Markdown","character_matrix":"人物卡Markdown","total_outline":"总纲Markdown"}',
          },
          {'role': 'user', 'content': transcript},
        ],
        tier: 'architect',
        temperature: 0.35,
      );
      final data = BridgeHttp.extractJsonObject(raw);
      final now = _store.nowIso();
      final created = await _db.createProject(NovelProject(
        title: (data['title'] ?? 'AI对话立项新书').toString(),
        genre: (data['genre'] ?? body['genre'] ?? '玄幻').toString(),
        logline: (data['logline'] ?? '').toString(),
        worldBible: (data['world_bible'] ?? '').toString(),
        characterMatrix: (data['character_matrix'] ?? '').toString(),
        totalOutline: (data['total_outline'] ?? '').toString(),
        createdAt: now,
        updatedAt: now,
      ));
      await BridgeHttp.sendJson(res, {'project': _projToJson(created, chapters: const [])});
      return true;
    }

    // Smart import TXT/MD semi-finished novel
    if (path == '/api/projects/smart-import' && m == 'POST') {
      final mp = await BridgeHttp.readMultipart(req);
      final bytes = mp.fileBytes ?? [];
      final text = utf8.decode(bytes, allowMalformed: true);
      final title = (mp.fields['title'] ?? '').trim().isNotEmpty
          ? mp.fields['title']!.trim()
          : (mp.fileName ?? '导入半成品').replaceAll(RegExp(r'\.(txt|md)$', caseSensitive: false), '');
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
          final chs = await _db.listChapters(pid);
          await BridgeHttp.sendJson(res, _projToJson(updated, chapters: chs));
          return true;
        }
        if (m == 'DELETE') {
          await _db.deleteProject(pid);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      final sub = segs.length >= 4 ? segs[3] : '';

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

      // SSE asset generation / revision / audit / style extract / chapter outline
      if ((sub == 'generate-asset' ||
              sub == 'revise-asset' ||
              sub == 'audit-world' ||
              sub == 'extract-style' ||
              sub == 'generate-chapter-outline') &&
          m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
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
            msgs = [
              {'role': 'system', 'content': '你是白金网文责编，请为指定章节撰写高爽感、有明确冲突与章末钩子的细纲。'},
              {'role': 'user', 'content': '书名：《${proj.title}》（${proj.genre}）\n总纲：${proj.totalOutline}\n请写第$cnum章「${body['title_hint'] ?? ''}」细纲。补充：${body['extra_instruction'] ?? ''}'},
            ];
          } else {
            saveField = (body['asset_type'] ?? 'world_bible').toString();
            final cur = (body['current_content'] ?? '').toString();
            final inst = (body['instruction'] ?? body['extra_instruction'] ?? '').toString();
            msgs = [
              {'role': 'system', 'content': '你是顶级商业网文架构师，请用结构化 Markdown 输出高质量设定文档。'},
              {
                'role': 'user',
                'content': sub == 'revise-asset'
                    ? '书名：《${proj.title}》\n请按意见修改 $saveField：\n修改意见：$inst\n\n当前内容：\n$cur'
                    : '书名：《${proj.title}》（${proj.genre}）\n卖点：${proj.logline}\n请撰写「$saveField」。补充要求：$inst',
              },
            ];
          }

          final buf = StringBuffer();
          await for (final tok in _llm.streamChatCompletion(settings, msgs, tier: 'architect', temperature: 0.65)) {
            buf.write(tok);
            await BridgeHttp.sendSseEvent(res, {'type': 'token', 'content': tok});
          }
          final full = buf.toString();
          if (saveField != null) {
            final now = _store.nowIso();
            final upd = switch (saveField) {
              'world_bible' => proj.copyWith(worldBible: full, updatedAt: now),
              'character_matrix' => proj.copyWith(characterMatrix: full, updatedAt: now),
              'total_outline' => proj.copyWith(totalOutline: full, updatedAt: now),
              'volume_outlines' => proj.copyWith(volumeOutlines: full, updatedAt: now),
              _ => proj,
            };
            await _db.updateProject(upd);
          } else if (styleTarget != null) {
            final scenes = WebnovelEngine.parseStyleFingerprint(proj.styleFingerprint);
            if (styleTarget == 'all') {
              scenes.addAll(WebnovelEngine.parseMultiSceneExtraction(full));
            } else {
              scenes[styleTarget] = full;
            }
            await _db.updateProject(proj.copyWith(
              styleFingerprint: WebnovelEngine.serializeStyleFingerprint(scenes),
              updatedAt: _store.nowIso(),
            ));
          }
          await BridgeHttp.sendSseEvent(res, {'type': 'done', 'content': full});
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
        final cur = (body['current_content'] ?? '').toString();
        final inst = (body['instruction'] ?? '').toString();
        final settings = await _db.getSettings();
        final out = await _llm.chatCompletion(
          settings,
          [
            {'role': 'system', 'content': '你是商业网文架构师，请按指令改写以下设定文档并直接输出修改后的全文。'},
            {'role': 'user', 'content': '指令：$inst\n\n原文：\n$cur'},
          ],
          tier: 'architect',
          temperature: 0.5,
        );
        final now = _store.nowIso();
        await BridgeHttp.sendJson(res, {'ok': true, 'field': field, 'content': out, 'updated_at': now});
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
          final raw = await _llm.chatCompletion(
            settings,
            [
              {
                'role': 'system',
                'content':
                    '严格输出合法 JSON：{"arc_theme":"本组剧情主线","chapters":[{"chapter_num":1,"title":"章名","pacing_role":"铺垫/爆发/反转","tension_score":7,"outline":"细纲"}]}',
              },
              {'role': 'user', 'content': '书名：《${proj.title}》\n总纲：${proj.totalOutline}\n请规划第 $start 至 ${start + count - 1} 章细纲。补充：${body['extra_instruction'] ?? ''}'},
            ],
            tier: 'architect',
            temperature: 0.6,
          );
          final obj = BridgeHttp.extractJsonObject(raw);
          final list = (obj['chapters'] as List?) ?? [];
          final autoCreate = body['auto_create_chapters'] == true;
          final outChs = <Map<String, dynamic>>[];
          for (int i = 0; i < list.length; i++) {
            final item = list[i];
            if (item is! Map) continue;
            final cnum = (item['chapter_num'] as num?)?.toInt() ?? (start + i);
            final ctitle = (item['title'] ?? '第$cnum章').toString();
            final cout = (item['outline'] ?? '').toString();
            int cid = 0;
            if (autoCreate) {
              final created = await _db.createChapter(Chapter(
                projectId: pid,
                chapterNum: cnum,
                title: ctitle,
                outline: cout,
                updatedAt: _store.nowIso(),
              ));
              cid = created.id ?? 0;
            }
            outChs.add({
              'id': cid,
              'chapter_num': cnum,
              'title': ctitle,
              'pacing_role': (item['pacing_role'] ?? '推进').toString(),
              'tension_score': (item['tension_score'] as num?)?.toInt() ?? 6,
              'outline': cout,
            });
          }
          await BridgeHttp.sendJson(res, {
            'arc_theme': (obj['arc_theme'] ?? '阶段剧情').toString(),
            'count': outChs.length,
            'chapters': outChs,
          });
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
          if (segs.length == 5) {
            if (m == 'PUT') {
              final body = await BridgeHttp.readJsonBody(req);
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
          }
          if (segs.length == 6 && segs[5] == 'close-loop' && m == 'POST') {
            final deAi = _formatDeAiReport(ch.content);
            await BridgeHttp.sendJson(res, {
              'de_ai_report': deAi,
              'summary': ch.summary.isNotEmpty ? ch.summary : '已完成本地结构化体检。',
              'consistency_issues': <dynamic>[],
              'entity_updates': <dynamic>[],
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
          final rows = cat.isNotEmpty
              ? await db.query('entities', where: 'project_id = ? AND category = ?', whereArgs: [pid, cat], orderBy: 'id DESC')
              : await db.query('entities', where: 'project_id = ?', whereArgs: [pid], orderBy: 'id DESC');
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
          await BridgeHttp.sendJson(res, {'inserted': 0, 'relations_inserted': 0});
          return true;
        }
        if (segs.length == 5 && m == 'PUT') {
          final eid = int.tryParse(segs[4]) ?? 0;
          final body = await BridgeHttp.readJsonBody(req);
          final upd = <String, Object?>{'updated_at': _store.nowIso()};
          for (final k in const ['name', 'aliases', 'category', 'status', 'trigger_keywords', 'description', 'last_updated_chapter']) {
            if (body.containsKey(k)) upd[k] = body[k];
          }
          await db.update('entities', upd, where: 'id = ?', whereArgs: [eid]);
          await BridgeHttp.sendJson(res, (await db.query('entities', where: 'id = ?', whereArgs: [eid])).first);
          return true;
        }
        if (segs.length == 5 && m == 'DELETE') {
          await db.delete('entities', where: 'id = ?', whereArgs: [int.tryParse(segs[4]) ?? 0]);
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
        if (segs.length == 5 && m == 'DELETE') {
          await db.delete('entity_relations', where: 'id = ?', whereArgs: [int.tryParse(segs[4]) ?? 0]);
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
        await BridgeHttp.sendJson(res, {
          'total_chapters': chs.length,
          'total_words': chs.fold<int>(0, (s, c) => s + c.wordCount),
          'open_foreshadows': <dynamic>[],
          'warnings': <String>[],
        });
        return true;
      }

      if (sub == 'foreshadow-dashboard' && m == 'GET') {
        final chs = await _db.listChapters(pid);
        final latest = chs.isEmpty ? 0 : chs.last.chapterNum;
        await BridgeHttp.sendJson(res, {
          'latest_chapter': latest,
          'total_count': 0,
          'open_count': 0,
          'overdue_count': 0,
          'items': <dynamic>[],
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
      final rawText = utf8.decode(bytes, allowMalformed: true);
      final title = (mp.fields['title'] ?? '').trim().isNotEmpty
          ? mp.fields['title']!.trim()
          : (mp.fileName ?? '参考书').replaceAll(RegExp(r'\.(txt|md)$', caseSensitive: false), '');
      final author = (mp.fields['author'] ?? '').trim();
      final created = await _db.importRagBook(
        title: title,
        author: author,
        fileName: mp.fileName ?? '$title.txt',
        rawText: rawText,
      );
      await BridgeHttp.sendJson(res, {..._ragBookToJson(created), 'async': false});
      return true;
    }
    if (path == '/api/rag/import-chunks' && m == 'POST') {
      final mp = await BridgeHttp.readMultipart(req);
      final raw = utf8.decode(mp.fileBytes ?? [], allowMalformed: true);
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final cnt = await _db.importRagPayloadJson(decoded);
      await BridgeHttp.sendJson(res, {'ok': true, 'imported': List.generate(cnt, (i) => {'book_id': i + 1, 'title': '已导入参考书', 'chunks': 1})});
      return true;
    }
    if (path == '/api/rag/sync-push' && m == 'POST') {
      final s = await _db.getSettings();
      final cnt = await _obj.pushRagLibraryToCloud(s, _db);
      await BridgeHttp.sendJson(res, {'ok': true, 'url': 'sync/moshu_rag_sync.json.gz', 'books_count': cnt});
      return true;
    }
    if (path == '/api/rag/sync-pull' && m == 'POST') {
      final s = await _db.getSettings();
      final cnt = await _obj.pullRagLibraryFromCloud(s, _db);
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
      await db.delete('trope_formulas', where: 'id = ?', whereArgs: [int.tryParse(segs[3]) ?? 0]);
      await BridgeHttp.sendJson(res, {'ok': true});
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
    if ((path == '/api/rag/fuse-books' || path == '/api/rag/fusion-refine') && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final focus = (body['extra_focus'] ?? body['instruction'] ?? '').toString();
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '你是起点/番茄爆款策划总监。输出合法 JSON：{"proposals":[{"title":"书名","genre":"流派","logline":"核心卖点","goldfinger":"金手指","conflict":"开篇冲突","fusion_notes":"融合拆解","viability_score":88}]}',
          },
          {'role': 'user', 'content': '请生成 3 套差异化融合选题方案。要求：$focus\n参考输入：${jsonEncode(body)}'},
        ],
        tier: 'architect',
        temperature: 0.75,
      );
      final obj = BridgeHttp.extractJsonObject(raw);
      final proposals = (obj['proposals'] as List?) ?? [];
      final db = await _store.readyDb();
      final hid = await db.insert('fusion_history', {
        'source_books_json': jsonEncode(body['source_books'] ?? const []),
        'extra_focus': focus,
        'note': path.endsWith('refine') ? '定向微调' : '多本融合',
        'proposals_json': jsonEncode(proposals),
        'created_at': _store.nowIso(),
      });
      await BridgeHttp.sendJson(res, {
        'history_id': hid,
        'proposals': proposals,
        'source_books': body['source_books'] ?? const <String>[],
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
      final rep = WebnovelEngine.runComplianceCheck((body['text'] ?? '').toString(), enabled: enabled);
      await BridgeHttp.sendJson(res, {
        'passed': rep.passed,
        'hit_count': rep.hits.length,
        'skipped': !enabled,
        'hits': rep.hits
            .map((h) => {'line': h.line, 'match': h.match, 'category': '平台合规', 'tip': h.tip, 'snippet': h.match})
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
            {'role': 'system', 'content': '你是白金网文精修编辑，请消除以下正文的 AI 套话与排比感，直接输出精修后正文。'},
            {'role': 'user', 'content': '问题清单：${body['issues_summary'] ?? ''}\n\n原文：\n${body['text'] ?? ''}'},
          ];
          temperature = 0.55;
        } else if (path == '/api/writer/slash-beat') {
          msgs = [
            {
              'role': 'system',
              'content': '请根据节拍指令，无缝衔接上下文写出 150~350 字高张力、无 AI 套壳词的网文正文（直接输出正文，禁“嘴角微微上扬/眼神微眯/空气仿佛凝固/心中暗想/不由得”）。',
            },
            {'role': 'user', 'content': '节拍指令：${body['beat_instruction'] ?? ''}\n上文：${body['preceding_text'] ?? ''}\n下文：${body['following_text'] ?? ''}'},
          ];
          maxTokens = 700;
        } else if (path == '/api/writer/expand-beat') {
          final beatObj = (body['beat'] is Map) ? Map<String, dynamic>.from(body['beat'] as Map) : <String, dynamic>{};
          final bw = ((beatObj['target_words'] as num?)?.toInt() ?? 450).clamp(220, 1200);
          maxTokens = max(400, (bw * 1.8).round());
          msgs = [
            {'role': 'system', 'content': '你是顶级网文作家，严格只写当前节拍的内容（约 $bw 字），严禁抢跑后续节拍或使用AI套壳词，直接输出正文。'},
            {'role': 'user', 'content': '当前节拍：${jsonEncode(beatObj)}\n已写正文尾部：${body['written_so_far'] ?? ''}'},
          ];
        } else {
          final pid = (body['project_id'] as num?)?.toInt();
          final proj = pid != null ? await _db.getProject(pid) : null;
          final volMemories = pid != null ? await _db.listVolumeMemories(pid) : const <VolumeMemory>[];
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
            draftText: (body['draft_text'] ?? '').toString(),
            instruction: instruction,
            targetWords: targetWords,
            includeWorldBible: body['include_world_bible'] != false,
            includeCharacters: body['include_characters'] != false,
            includeStyleFingerprint: body['include_style_fingerprint'] != false,
            styleScene: styleScene,
            referenceChunks: refChunks,
            volumeMemories: volMemories,
          );
        }

        final buf = StringBuffer();
        await for (final tok in _llm.streamChatCompletion(
          settings,
          msgs,
          tier: 'writer',
          temperature: temperature,
          maxTokens: maxTokens,
          frequencyPenalty: frequencyPenalty,
          presencePenalty: presencePenalty,
        )) {
          buf.write(tok);
          await BridgeHttp.sendSseEvent(res, {'type': 'token', 'content': tok});
        }
        final finalText = buf.toString();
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
      final out = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': '你是网文精修专家。请针对选中片段执行 $act 操作，直接输出改写后的文本。'},
          {'role': 'user', 'content': '指令：${body['instruction'] ?? ''}\n选中文本：${body['selected_text'] ?? ''}'},
        ],
        tier: 'writer',
        temperature: 0.7,
      );
      await BridgeHttp.sendJson(res, {'variants': [out.trim()], 'action': act});
      return true;
    }

    if (path == '/api/writer/ghost-complete' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final out = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': '请顺着末尾无缝续写 1~2 句网文正文，只输出续写部分。'},
          {'role': 'user', 'content': (body['preceding_text'] ?? '').toString()},
        ],
        tier: 'fast',
        temperature: 0.7,
      );
      await BridgeHttp.sendJson(res, {'suggestion': out.trim()});
      return true;
    }

    if (path == '/api/writer/plan-beats' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final settings = await _db.getSettings();
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '请将本章细纲拆分为 4 个连续节拍，严格输出合法 JSON：{"chapter_hook_goal":"章末钩子","beats":[{"beat_index":1,"title":"节拍名","goal":"目标","conflict":"冲突","target_words":500,"must_include":"关键细节"}]}',
          },
          {'role': 'user', 'content': '章纲：${body['chapter_outline'] ?? ''}\n指令：${body['instruction'] ?? ''}'},
        ],
        tier: 'architect',
        temperature: 0.45,
      );
      final obj = BridgeHttp.extractJsonObject(raw);
      await BridgeHttp.sendJson(res, {
        'chapter_hook_goal': (obj['chapter_hook_goal'] ?? '').toString(),
        'beats': (obj['beats'] as List?) ?? const [],
        'triggered_entities': const <String>[],
      });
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
}

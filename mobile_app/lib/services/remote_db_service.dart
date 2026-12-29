import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models/app_models.dart';
import 'local_db_service.dart';

class RemoteDbService {
  RemoteDbService._();
  static final RemoteDbService instance = RemoteDbService._();

  String _cleanUrl(String url) {
    final t = url.trim();
    return t.endsWith('/') ? t.substring(0, t.length - 1) : t;
  }

  Map<String, String> _headers(AppSettings s) {
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (s.storageMode == 'supabase') {
      if (s.remoteDbKey.trim().isNotEmpty) {
        headers['apikey'] = s.remoteDbKey.trim();
        headers['Authorization'] = 'Bearer ${s.remoteDbKey.trim()}';
      }
      headers['Prefer'] = 'return=representation';
    } else if (s.remoteDbKey.trim().isNotEmpty) {
      headers['Authorization'] = 'Bearer ${s.remoteDbKey.trim()}';
    }
    return headers;
  }

  Future<String> testConnection(AppSettings s) async {
    final base = _cleanUrl(s.remoteDbUrl);
    if (base.isEmpty) {
      throw Exception('请先填写远程数据库 / 服务端地址');
    }
    final uri = s.storageMode == 'supabase'
        ? Uri.parse('$base/rest/v1/projects?select=id&limit=1')
        : Uri.parse('$base/api/projects');
    final res = await http.get(uri, headers: _headers(s)).timeout(const Duration(seconds: 12));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('连接失败 (${res.statusCode}): ${res.body}');
    }
    final list = jsonDecode(utf8.decode(res.bodyBytes));
    final count = list is List ? list.length : 0;
    return '远程数据库连接成功（当前检测到 $count 个项目记录）';
  }

  Future<int> pushLocalToRemote(AppSettings s, LocalDbService db) async {
    final base = _cleanUrl(s.remoteDbUrl);
    if (base.isEmpty) throw Exception('请先填写远程数据库地址');
    final projects = await db.listProjects();
    int synced = 0;

    if (s.storageMode == 'supabase') {
      for (final p in projects) {
        final pRes = await http.post(
          Uri.parse('$base/rest/v1/projects'),
          headers: {..._headers(s), 'Prefer': 'resolution=merge-duplicates,return=representation'},
          body: jsonEncode({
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
          }),
        );
        if (pRes.statusCode >= 200 && pRes.statusCode < 300) {
          synced++;
        }
      }
      return synced;
    }

    // remote_backend (FastAPI /api/projects)
    final existingRes = await http.get(Uri.parse('$base/api/projects'), headers: _headers(s));
    final existingList = existingRes.statusCode == 200
        ? (jsonDecode(utf8.decode(existingRes.bodyBytes)) as List)
        : <dynamic>[];
    final titleToRemoteId = <String, int>{};
    for (final item in existingList) {
      if (item is Map && item['title'] != null && item['id'] != null) {
        titleToRemoteId[item['title'].toString()] = (item['id'] as num).toInt();
      }
    }

    for (final p in projects) {
      int? remotePid = titleToRemoteId[p.title];
      if (remotePid == null) {
        final createRes = await http.post(
          Uri.parse('$base/api/projects'),
          headers: _headers(s),
          body: jsonEncode({
            'title': p.title,
            'genre': p.genre,
            'logline': p.logline,
            'outline_style': p.outlineStyle,
          }),
        );
        if (createRes.statusCode >= 200 && createRes.statusCode < 300) {
          final created = jsonDecode(utf8.decode(createRes.bodyBytes)) as Map<String, dynamic>;
          remotePid = (created['id'] as num?)?.toInt();
        }
      }
      if (remotePid == null) continue;

      await http.put(
        Uri.parse('$base/api/projects/$remotePid'),
        headers: _headers(s),
        body: jsonEncode({
          'title': p.title,
          'genre': p.genre,
          'logline': p.logline,
          'world_bible': p.worldBible,
          'character_matrix': p.characterMatrix,
          'total_outline': p.totalOutline,
          'volume_outlines': p.volumeOutlines,
          'style_fingerprint': p.styleFingerprint,
          'benchmark_report_id': p.benchmarkReportId,
        }),
      );

      if (p.id != null) {
        final chapters = await db.listChapters(p.id!);
        final detailRes = await http.get(Uri.parse('$base/api/projects/$remotePid'), headers: _headers(s));
        final remoteChapters = detailRes.statusCode == 200
            ? ((jsonDecode(utf8.decode(detailRes.bodyBytes))['chapters'] as List?) ?? [])
            : <dynamic>[];
        final numToRemoteChId = <int, int>{};
        for (final rc in remoteChapters) {
          if (rc is Map && rc['chapter_num'] != null && rc['id'] != null) {
            numToRemoteChId[(rc['chapter_num'] as num).toInt()] = (rc['id'] as num).toInt();
          }
        }
        for (final ch in chapters) {
          final rcid = numToRemoteChId[ch.chapterNum];
          if (rcid == null) {
            await http.post(
              Uri.parse('$base/api/projects/$remotePid/chapters'),
              headers: _headers(s),
              body: jsonEncode({
                'chapter_num': ch.chapterNum,
                'title': ch.title,
                'outline': ch.outline,
                'content': ch.content,
                'summary': ch.summary,
                'story_day': ch.storyDay,
                'story_location': ch.storyLocation,
              }),
            );
          } else {
            await http.put(
              Uri.parse('$base/api/projects/$remotePid/chapters/$rcid'),
              headers: _headers(s),
              body: jsonEncode({
                'title': ch.title,
                'outline': ch.outline,
                'content': ch.content,
                'summary': ch.summary,
                'story_day': ch.storyDay,
                'story_location': ch.storyLocation,
              }),
            );
          }
        }
      }
      synced++;
    }
    return synced;
  }

  Future<int> pullRemoteToLocal(AppSettings s, LocalDbService db) async {
    final base = _cleanUrl(s.remoteDbUrl);
    if (base.isEmpty) throw Exception('请先填写远程数据库地址');
    final uri = s.storageMode == 'supabase'
        ? Uri.parse('$base/rest/v1/projects?select=*')
        : Uri.parse('$base/api/projects');
    final res = await http.get(uri, headers: _headers(s)).timeout(const Duration(seconds: 20));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('拉取失败 (${res.statusCode}): ${res.body}');
    }
    final list = jsonDecode(utf8.decode(res.bodyBytes)) as List;
    final localProjects = await db.listProjects();
    final localByTitle = {for (final p in localProjects) p.title: p};
    int pulled = 0;

    for (final raw in list) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString();
      if (title.isEmpty) continue;
      final now = DateTime.now().toIso8601String().substring(0, 19);

      Map<String, dynamic> fullProj = Map<String, dynamic>.from(raw);
      List<dynamic> remoteChapters = [];
      if (s.storageMode != 'supabase' && raw['id'] != null) {
        final dRes = await http.get(Uri.parse('$base/api/projects/${raw['id']}'), headers: _headers(s));
        if (dRes.statusCode == 200) {
          fullProj = jsonDecode(utf8.decode(dRes.bodyBytes)) as Map<String, dynamic>;
          remoteChapters = (fullProj['chapters'] as List?) ?? [];
        }
      } else if (s.storageMode == 'supabase' && raw['id'] != null) {
        final cRes = await http.get(
          Uri.parse('$base/rest/v1/chapters?project_id=eq.${raw['id']}&order=chapter_num.asc'),
          headers: _headers(s),
        );
        if (cRes.statusCode == 200) {
          remoteChapters = jsonDecode(utf8.decode(cRes.bodyBytes)) as List;
        }
      }

      final existing = localByTitle[title];
      int localPid;
      if (existing == null) {
        final created = await db.createProject(
          NovelProject(
            title: title,
            genre: (fullProj['genre'] ?? '网文').toString(),
            logline: (fullProj['logline'] ?? '').toString(),
            outlineStyle: (fullProj['outline_style'] ?? 'chronicle').toString(),
            worldBible: (fullProj['world_bible'] ?? '').toString(),
            characterMatrix: (fullProj['character_matrix'] ?? '').toString(),
            totalOutline: (fullProj['total_outline'] ?? '').toString(),
            volumeOutlines: (fullProj['volume_outlines'] ?? '').toString(),
            styleFingerprint: (fullProj['style_fingerprint'] ?? '').toString(),
            benchmarkReportId: (fullProj['benchmark_report_id'] as num?)?.toInt() ?? 0,
            lockedFieldsJson: (fullProj['locked_fields_json'] ?? '[]').toString(),
            dirtyFieldsJson: (fullProj['dirty_fields_json'] ?? '{}').toString(),
            createdAt: (fullProj['created_at'] ?? now).toString(),
            updatedAt: (fullProj['updated_at'] ?? now).toString(),
          ),
        );
        localPid = created.id!;
      } else {
        await db.updateProject(
          existing.copyWith(
            genre: (fullProj['genre'] ?? existing.genre).toString(),
            logline: (fullProj['logline'] ?? existing.logline).toString(),
            outlineStyle: (fullProj['outline_style'] ?? existing.outlineStyle).toString(),
            worldBible: (fullProj['world_bible'] ?? existing.worldBible).toString(),
            characterMatrix: (fullProj['character_matrix'] ?? existing.characterMatrix).toString(),
            totalOutline: (fullProj['total_outline'] ?? existing.totalOutline).toString(),
            volumeOutlines: (fullProj['volume_outlines'] ?? existing.volumeOutlines).toString(),
            styleFingerprint: (fullProj['style_fingerprint'] ?? existing.styleFingerprint).toString(),
            benchmarkReportId: (fullProj['benchmark_report_id'] as num?)?.toInt() ?? existing.benchmarkReportId,
            lockedFieldsJson: (fullProj['locked_fields_json'] ?? existing.lockedFieldsJson).toString(),
            dirtyFieldsJson: (fullProj['dirty_fields_json'] ?? existing.dirtyFieldsJson).toString(),
            updatedAt: now,
          ),
        );
        localPid = existing.id!;
      }

      final localChs = await db.listChapters(localPid);
      final localByNum = {for (final c in localChs) c.chapterNum: c};
      for (final rc in remoteChapters) {
        if (rc is! Map) continue;
        final cNum = (rc['chapter_num'] as num?)?.toInt() ?? 1;
        final existingCh = localByNum[cNum];
        if (existingCh == null) {
          final contentStr = (rc['content'] ?? '').toString();
          await db.createChapter(
            Chapter(
              projectId: localPid,
              chapterNum: cNum,
              title: (rc['title'] ?? '第$cNum章').toString(),
              outline: (rc['outline'] ?? '').toString(),
              content: contentStr,
              summary: (rc['summary'] ?? '').toString(),
              storyDay: (rc['story_day'] ?? '').toString(),
              storyLocation: (rc['story_location'] ?? '').toString(),
              contentHash: Chapter.computeContentHash(contentStr),
              isLocked: (rc['is_locked'] as num?)?.toInt() ?? 0,
              outlineLocked: (rc['outline_locked'] as num?)?.toInt() ?? 0,
              contentLocked: (rc['content_locked'] as num?)?.toInt() ?? 0,
              dirtyFlag: (rc['dirty_flag'] as num?)?.toInt() ?? 0,
              dirtyReason: (rc['dirty_reason'] ?? '').toString(),
              dirtySource: (rc['dirty_source'] ?? '').toString(),
              dirtyUpdatedAt: (rc['dirty_updated_at'] ?? '').toString(),
              updatedAt: now,
            ),
          );
        } else {
          final contentStr = (rc['content'] ?? existingCh.content).toString();
          await db.updateChapter(
            existingCh.copyWith(
              title: (rc['title'] ?? existingCh.title).toString(),
              outline: (rc['outline'] ?? existingCh.outline).toString(),
              content: contentStr,
              summary: (rc['summary'] ?? existingCh.summary).toString(),
              storyDay: (rc['story_day'] ?? existingCh.storyDay).toString(),
              storyLocation: (rc['story_location'] ?? existingCh.storyLocation).toString(),
              contentHash: Chapter.computeContentHash(contentStr),
              isLocked: (rc['is_locked'] as num?)?.toInt() ?? existingCh.isLocked,
              outlineLocked: (rc['outline_locked'] as num?)?.toInt() ?? existingCh.outlineLocked,
              contentLocked: (rc['content_locked'] as num?)?.toInt() ?? existingCh.contentLocked,
              dirtyFlag: (rc['dirty_flag'] as num?)?.toInt() ?? existingCh.dirtyFlag,
              dirtyReason: (rc['dirty_reason'] ?? existingCh.dirtyReason).toString(),
              dirtySource: (rc['dirty_source'] ?? existingCh.dirtySource).toString(),
              dirtyUpdatedAt: (rc['dirty_updated_at'] ?? existingCh.dirtyUpdatedAt).toString(),
              updatedAt: now,
            ),
          );
        }
      }
      pulled++;
    }
    return pulled;
  }
}

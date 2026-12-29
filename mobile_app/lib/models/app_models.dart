import 'dart:convert';
import 'package:crypto/crypto.dart';

bool _parseBoolSetting(String? raw, {bool defaultValue = true}) {
  if (raw == null) return defaultValue;
  final s = raw.trim().toLowerCase();
  if (s.isEmpty) return defaultValue;
  if (s == '1' || s == 'true' || s == 'yes' || s == 'on') return true;
  if (s == '0' || s == 'false' || s == 'no' || s == 'off') return false;
  return defaultValue;
}

class AppSettings {
  String llmBaseUrl;
  String llmApiKey;
  String llmModel;
  String architectBaseUrl;
  String architectApiKey;
  String architectModel;
  String fastBaseUrl;
  String fastApiKey;
  String fastModel;
  String architectThinkingMode; // 'auto' | 'enabled' | 'disabled' | 'default'
  String writerThinkingMode;
  String fastThinkingMode;
  String storageDirPath;
  bool autoSyncMarkdown;
  bool autoCloudSync;
  bool complianceEnabled;
  bool reviewsInAiEnabled;
  String storageMode; // 'local' | 'remote_backend' | 'supabase'
  String remoteDbUrl;
  String remoteDbKey;
  String objProvider; // 's3' | 'supabase_storage'
  String objEndpoint;
  String objBucket;
  String objRegion;
  String objAccessKey;
  String objSecretKey;

  AppSettings({
    this.llmBaseUrl = 'https://api.deepseek.com/v1',
    this.llmApiKey = '',
    this.llmModel = 'deepseek-chat',
    this.architectBaseUrl = '',
    this.architectApiKey = '',
    this.architectModel = 'deepseek-reasoner',
    this.fastBaseUrl = '',
    this.fastApiKey = '',
    this.fastModel = '',
    this.architectThinkingMode = 'auto',
    this.writerThinkingMode = 'auto',
    this.fastThinkingMode = 'auto',
    this.storageDirPath = '',
    this.autoSyncMarkdown = true,
    this.autoCloudSync = true,
    this.complianceEnabled = true,
    this.reviewsInAiEnabled = true,
    this.storageMode = 'local',
    this.remoteDbUrl = '',
    this.remoteDbKey = '',
    this.objProvider = 's3',
    this.objEndpoint = '',
    this.objBucket = '',
    this.objRegion = 'auto',
    this.objAccessKey = '',
    this.objSecretKey = '',
  });

  Map<String, String> toSettingsMap() => {
        'llm_base_url': llmBaseUrl,
        'llm_api_key': llmApiKey,
        'llm_model': llmModel,
        'architect_llm_base_url': architectBaseUrl,
        'architect_llm_api_key': architectApiKey,
        'architect_llm_model': architectModel,
        'fast_llm_base_url': fastBaseUrl,
        'fast_llm_api_key': fastApiKey,
        'fast_llm_model': fastModel,
        'architect_thinking_mode': architectThinkingMode,
        'writer_thinking_mode': writerThinkingMode,
        'fast_thinking_mode': fastThinkingMode,
        'storage_dir_path': storageDirPath,
        'auto_sync_markdown': autoSyncMarkdown ? '1' : '0',
        'auto_cloud_sync': autoCloudSync ? 'true' : 'false',
        'compliance_enabled': complianceEnabled ? 'true' : 'false',
        'reviews_in_ai_enabled': reviewsInAiEnabled ? 'true' : 'false',
        'storage_mode': storageMode,
        'remote_db_url': remoteDbUrl,
        'remote_db_key': remoteDbKey,
        'obj_provider': objProvider,
        'obj_endpoint': objEndpoint,
        'obj_bucket': objBucket,
        'obj_region': objRegion,
        'obj_access_key': objAccessKey,
        'obj_secret_key': objSecretKey,
      };

  factory AppSettings.fromMap(Map<String, String> m) => AppSettings(
        llmBaseUrl: (m['llm_base_url'] ?? 'https://api.deepseek.com/v1').trim(),
        llmApiKey: (m['llm_api_key'] ?? '').trim(),
        llmModel: (m['llm_model'] ?? 'deepseek-chat').trim(),
        architectBaseUrl: (m['architect_llm_base_url'] ?? '').trim(),
        architectApiKey: (m['architect_llm_api_key'] ?? '').trim(),
        architectModel: (m['architect_llm_model'] ?? 'deepseek-reasoner').trim(),
        fastBaseUrl: (m['fast_llm_base_url'] ?? '').trim(),
        fastApiKey: (m['fast_llm_api_key'] ?? '').trim(),
        fastModel: (m['fast_llm_model'] ?? '').trim(),
        architectThinkingMode: _normThinkingMode(m['architect_thinking_mode']),
        writerThinkingMode: _normThinkingMode(m['writer_thinking_mode']),
        fastThinkingMode: _normThinkingMode(m['fast_thinking_mode']),
        storageDirPath: (m['storage_dir_path'] ?? '').trim(),
        autoSyncMarkdown: _parseBoolSetting(m['auto_sync_markdown'], defaultValue: true),
        autoCloudSync: _parseBoolSetting(m['auto_cloud_sync'], defaultValue: true),
        complianceEnabled: _parseBoolSetting(m['compliance_enabled'], defaultValue: true),
        reviewsInAiEnabled: _parseBoolSetting(m['reviews_in_ai_enabled'], defaultValue: true),
        storageMode: normalizeStorageMode(m['storage_mode'] ?? 'local'),
        remoteDbUrl: (m['remote_db_url'] ?? m['pg_dsn'] ?? '').trim(),
        remoteDbKey: (m['remote_db_key'] ?? '').trim(),
        objProvider: (m['obj_provider'] ?? 's3').trim(),
        objEndpoint: (m['obj_endpoint'] ?? '').trim(),
        objBucket: (m['obj_bucket'] ?? '').trim(),
        objRegion: ((m['obj_region'] ?? '').trim().isEmpty ? 'auto' : m['obj_region']!).trim(),
        objAccessKey: (m['obj_access_key'] ?? '').trim(),
        objSecretKey: (m['obj_secret_key'] ?? '').trim(),
      );

  static String _normThinkingMode(String? raw) {
    final s = (raw ?? 'auto').trim().toLowerCase();
    if (s == 'enabled' || s == 'disabled' || s == 'default' || s == 'auto') return s;
    return 'auto';
  }

  static String normalizeStorageMode(String raw) {
    final s = raw.trim().toLowerCase();
    if (s == 's3' || s == 'cos' || s == 'r2' || s == 'oss' || s == 'object_storage') {
      return 'object_storage';
    }
    if (s == 'pg' || s == 'postgres' || s == 'postgresql' || s == 'remote_pg') {
      return 'remote_pg';
    }
    if (s == 'supabase' || s == 'remote_backend' || s == 'remote') {
      return s == 'supabase' ? 'supabase' : 'remote_backend';
    }
    return s.isEmpty ? 'local' : s;
  }

  /// Normalizes imported desktop/mobile settings JSON (`lkong_writer_config.json` / `moshu_writer_config.json`).
  static Map<String, String> normalizeImportedMap(Map<String, dynamic> raw) {
    final norm = <String, String>{};
    raw.forEach((k, v) {
      if (v == null) return;
      norm[k.toString().trim()] = v.toString().trim();
    });
    if ((norm['remote_db_url'] ?? '').isEmpty && (norm['pg_dsn'] ?? '').isNotEmpty) {
      norm['remote_db_url'] = norm['pg_dsn']!;
    }
    final rawMode = (norm['storage_mode'] ?? '').trim();
    final hasObj = (norm['obj_endpoint'] ?? '').isNotEmpty && (norm['obj_bucket'] ?? '').isNotEmpty;
    final hasPg = (norm['remote_db_url'] ?? '').isNotEmpty;
    if (rawMode.isEmpty) {
      if (hasObj) {
        norm['storage_mode'] = 'object_storage';
      } else if (hasPg) {
        norm['storage_mode'] = 'remote_pg';
      } else {
        norm['storage_mode'] = 'local';
      }
    } else {
      norm['storage_mode'] = normalizeStorageMode(rawMode);
    }
    return norm;
  }

  factory AppSettings.fromImportedMap(Map<String, dynamic> raw) =>
      AppSettings.fromMap(normalizeImportedMap(raw));
}

class NovelProject {
  final int? id;
  final String title;
  final String genre;
  final String logline;
  final String outlineStyle;
  final String worldBible;
  final String characterMatrix;
  final String totalOutline;
  final String volumeOutlines;
  final String styleFingerprint;
  final int benchmarkReportId;
  final String lockedFieldsJson;
  final String dirtyFieldsJson;
  final String createdAt;
  final String updatedAt;

  NovelProject({
    this.id,
    required this.title,
    required this.genre,
    this.logline = '',
    this.outlineStyle = 'chronicle',
    this.worldBible = '',
    this.characterMatrix = '',
    this.totalOutline = '',
    this.volumeOutlines = '',
    this.styleFingerprint = '',
    this.benchmarkReportId = 0,
    this.lockedFieldsJson = '[]',
    this.dirtyFieldsJson = '{}',
    required this.createdAt,
    required this.updatedAt,
  });

  NovelProject copyWith({
    int? id,
    String? title,
    String? genre,
    String? logline,
    String? outlineStyle,
    String? worldBible,
    String? characterMatrix,
    String? totalOutline,
    String? volumeOutlines,
    String? styleFingerprint,
    int? benchmarkReportId,
    String? lockedFieldsJson,
    String? dirtyFieldsJson,
    String? createdAt,
    String? updatedAt,
  }) {
    return NovelProject(
      id: id ?? this.id,
      title: title ?? this.title,
      genre: genre ?? this.genre,
      logline: logline ?? this.logline,
      outlineStyle: outlineStyle ?? this.outlineStyle,
      worldBible: worldBible ?? this.worldBible,
      characterMatrix: characterMatrix ?? this.characterMatrix,
      totalOutline: totalOutline ?? this.totalOutline,
      volumeOutlines: volumeOutlines ?? this.volumeOutlines,
      styleFingerprint: styleFingerprint ?? this.styleFingerprint,
      benchmarkReportId: benchmarkReportId ?? this.benchmarkReportId,
      lockedFieldsJson: lockedFieldsJson ?? this.lockedFieldsJson,
      dirtyFieldsJson: dirtyFieldsJson ?? this.dirtyFieldsJson,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toDbMap() => {
        if (id != null) 'id': id,
        'title': title,
        'genre': genre,
        'logline': logline,
        'outline_style': outlineStyle,
        'world_bible': worldBible,
        'character_matrix': characterMatrix,
        'total_outline': totalOutline,
        'volume_outlines': volumeOutlines,
        'style_fingerprint': styleFingerprint,
        'benchmark_report_id': benchmarkReportId,
        'locked_fields_json': lockedFieldsJson,
        'dirty_fields_json': dirtyFieldsJson,
        'created_at': createdAt,
        'updated_at': updatedAt,
      };

  factory NovelProject.fromDbMap(Map<String, Object?> m) => NovelProject(
        id: m['id'] as int?,
        title: (m['title'] as String?) ?? '',
        genre: (m['genre'] as String?) ?? '',
        logline: (m['logline'] as String?) ?? '',
        outlineStyle: (m['outline_style'] as String?) ?? 'chronicle',
        worldBible: (m['world_bible'] as String?) ?? '',
        characterMatrix: (m['character_matrix'] as String?) ?? '',
        totalOutline: (m['total_outline'] as String?) ?? '',
        volumeOutlines: (m['volume_outlines'] as String?) ?? '',
        styleFingerprint: (m['style_fingerprint'] as String?) ?? '',
        benchmarkReportId: (m['benchmark_report_id'] as num?)?.toInt() ?? 0,
        lockedFieldsJson: (m['locked_fields_json'] as String?)?.isNotEmpty == true ? m['locked_fields_json'] as String : '[]',
        dirtyFieldsJson: (m['dirty_fields_json'] as String?)?.isNotEmpty == true ? m['dirty_fields_json'] as String : '{}',
        createdAt: (m['created_at'] as String?) ?? '',
        updatedAt: (m['updated_at'] as String?) ?? '',
      );
}

class VolumeMemory {
  final int? id;
  final int projectId;
  final int volumeIndex;
  final int chapterStart;
  final int chapterEnd;
  final String summary;
  final String openForeshadows;
  final String updatedAt;

  VolumeMemory({
    this.id,
    required this.projectId,
    this.volumeIndex = 1,
    required this.chapterStart,
    required this.chapterEnd,
    required this.summary,
    this.openForeshadows = '',
    required this.updatedAt,
  });

  Map<String, Object?> toDbMap() => {
        if (id != null) 'id': id,
        'project_id': projectId,
        'volume_index': volumeIndex,
        'chapter_start': chapterStart,
        'chapter_end': chapterEnd,
        'summary': summary,
        'open_foreshadows': openForeshadows,
        'updated_at': updatedAt,
      };

  factory VolumeMemory.fromDbMap(Map<String, Object?> m) => VolumeMemory(
        id: (m['id'] as num?)?.toInt(),
        projectId: (m['project_id'] as num?)?.toInt() ?? 0,
        volumeIndex: (m['volume_index'] as num?)?.toInt() ?? 1,
        chapterStart: (m['chapter_start'] as num?)?.toInt() ?? 1,
        chapterEnd: (m['chapter_end'] as num?)?.toInt() ?? 1,
        summary: (m['summary'] as String?) ?? '',
        openForeshadows: (m['open_foreshadows'] as String?) ?? '',
        updatedAt: (m['updated_at'] as String?) ?? '',
      );
}

class Chapter {
  final int? id;
  final int projectId;
  final int chapterNum;
  final String title;
  final String outline;
  final String content;
  final String summary;
  final String storyDay;
  final String storyLocation;
  final String contentHash;
  final int wordCount;
  final int isLocked;
  final int outlineLocked;
  final int contentLocked;
  final int dirtyFlag;
  final String dirtyReason;
  final String dirtySource;
  final String dirtyUpdatedAt;
  final String updatedAt;

  Chapter({
    this.id,
    required this.projectId,
    required this.chapterNum,
    required this.title,
    this.outline = '',
    this.content = '',
    this.summary = '',
    this.storyDay = '',
    this.storyLocation = '',
    this.contentHash = '',
    this.wordCount = 0,
    this.isLocked = 0,
    this.outlineLocked = 0,
    this.contentLocked = 0,
    this.dirtyFlag = 0,
    this.dirtyReason = '',
    this.dirtySource = '',
    this.dirtyUpdatedAt = '',
    required this.updatedAt,
  });

  static String computeContentHash(String content) {
    final clean = content.replaceAll('\r\n', '\n').trim();
    if (clean.isEmpty) return '';
    return sha256.convert(utf8.encode(clean)).toString().substring(0, 16);
  }

  Chapter copyWith({
    int? id,
    int? projectId,
    int? chapterNum,
    String? title,
    String? outline,
    String? content,
    String? summary,
    String? storyDay,
    String? storyLocation,
    String? contentHash,
    int? wordCount,
    int? isLocked,
    int? outlineLocked,
    int? contentLocked,
    int? dirtyFlag,
    String? dirtyReason,
    String? dirtySource,
    String? dirtyUpdatedAt,
    String? updatedAt,
  }) {
    return Chapter(
      id: id ?? this.id,
      projectId: projectId ?? this.projectId,
      chapterNum: chapterNum ?? this.chapterNum,
      title: title ?? this.title,
      outline: outline ?? this.outline,
      content: content ?? this.content,
      summary: summary ?? this.summary,
      storyDay: storyDay ?? this.storyDay,
      storyLocation: storyLocation ?? this.storyLocation,
      contentHash: contentHash ?? this.contentHash,
      wordCount: wordCount ?? this.wordCount,
      isLocked: isLocked ?? this.isLocked,
      outlineLocked: outlineLocked ?? this.outlineLocked,
      contentLocked: contentLocked ?? this.contentLocked,
      dirtyFlag: dirtyFlag ?? this.dirtyFlag,
      dirtyReason: dirtyReason ?? this.dirtyReason,
      dirtySource: dirtySource ?? this.dirtySource,
      dirtyUpdatedAt: dirtyUpdatedAt ?? this.dirtyUpdatedAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toDbMap() {
    final effHash = contentHash.trim().isNotEmpty ? contentHash.trim() : computeContentHash(content);
    return {
      if (id != null) 'id': id,
      'project_id': projectId,
      'chapter_num': chapterNum,
      'title': title,
      'outline': outline,
      'content': content,
      'summary': summary,
      'story_day': storyDay,
      'story_location': storyLocation,
      'content_hash': effHash,
      'word_count': wordCount,
      'is_locked': isLocked,
      'outline_locked': outlineLocked,
      'content_locked': contentLocked,
      'dirty_flag': dirtyFlag,
      'dirty_reason': dirtyReason,
      'dirty_source': dirtySource,
      'dirty_updated_at': dirtyUpdatedAt,
      'updated_at': updatedAt,
    };
  }

  factory Chapter.fromDbMap(Map<String, Object?> m) {
    final contentStr = (m['content'] as String?) ?? '';
    final rawHash = (m['content_hash'] as String?) ?? '';
    return Chapter(
      id: m['id'] as int?,
      projectId: (m['project_id'] as int?) ?? 0,
      chapterNum: (m['chapter_num'] as int?) ?? 1,
      title: (m['title'] as String?) ?? '',
      outline: (m['outline'] as String?) ?? '',
      content: contentStr,
      summary: (m['summary'] as String?) ?? '',
      storyDay: (m['story_day'] as String?) ?? '',
      storyLocation: (m['story_location'] as String?) ?? '',
      contentHash: rawHash.trim().isNotEmpty ? rawHash.trim() : computeContentHash(contentStr),
      wordCount: (m['word_count'] as int?) ?? 0,
      isLocked: (m['is_locked'] as num?)?.toInt() ?? 0,
      outlineLocked: (m['outline_locked'] as num?)?.toInt() ?? 0,
      contentLocked: (m['content_locked'] as num?)?.toInt() ?? 0,
      dirtyFlag: (m['dirty_flag'] as num?)?.toInt() ?? 0,
      dirtyReason: (m['dirty_reason'] as String?) ?? '',
      dirtySource: (m['dirty_source'] as String?) ?? '',
      dirtyUpdatedAt: (m['dirty_updated_at'] as String?) ?? '',
      updatedAt: (m['updated_at'] as String?) ?? '',
    );
  }
}

class RagBook {
  final int? id;
  final String title;
  final String author;
  final String fileName;
  final int totalChunks;
  final int totalChars;
  final int deepAnalyzedChunks;
  final String bookReport;
  final String createdAt;

  RagBook({
    this.id,
    required this.title,
    this.author = '',
    required this.fileName,
    this.totalChunks = 0,
    this.totalChars = 0,
    this.deepAnalyzedChunks = 0,
    this.bookReport = '',
    required this.createdAt,
  });

  Map<String, Object?> toDbMap() => {
        if (id != null) 'id': id,
        'title': title,
        'author': author,
        'file_name': fileName,
        'total_chunks': totalChunks,
        'total_chars': totalChars,
        'deep_analyzed_chunks': deepAnalyzedChunks,
        'book_report': bookReport,
        'created_at': createdAt,
      };

  factory RagBook.fromDbMap(Map<String, Object?> m) => RagBook(
        id: m['id'] as int?,
        title: (m['title'] as String?) ?? '',
        author: (m['author'] as String?) ?? '',
        fileName: (m['file_name'] as String?) ?? '',
        totalChunks: (m['total_chunks'] as int?) ?? 0,
        totalChars: (m['total_chars'] as int?) ?? 0,
        deepAnalyzedChunks: (m['deep_analyzed_chunks'] as int?) ?? 0,
        bookReport: (m['book_report'] as String?) ?? '',
        createdAt: (m['created_at'] as String?) ?? '',
      );
}

class RagChunk {
  final int? id;
  final int bookId;
  final String bookTitle;
  final String chapterTitle;
  final int chunkIndex;
  final String content;
  final String summary;
  final List<String> tags;
  final Map<String, String> dimensions;
  final int charCount;
  final double score;

  RagChunk({
    this.id,
    required this.bookId,
    this.bookTitle = '',
    required this.chapterTitle,
    required this.chunkIndex,
    required this.content,
    this.summary = '',
    this.tags = const [],
    this.dimensions = const {},
    this.charCount = 0,
    this.score = 0,
  });
}

class GachaProposal {
  final String title;
  final String genre;
  final String rarity;
  final List<String> hookTags;
  final String logline;
  final String goldfinger;
  final String openingConflict;

  GachaProposal({
    required this.title,
    required this.genre,
    this.rarity = 'SR',
    this.hookTags = const [],
    required this.logline,
    required this.goldfinger,
    required this.openingConflict,
  });

  factory GachaProposal.fromJson(Map<String, dynamic> j) => GachaProposal(
        title: (j['title'] ?? '未命名方案').toString(),
        genre: (j['genre'] ?? '玄幻').toString(),
        rarity: (j['rarity'] ?? 'SR').toString(),
        hookTags: (j['hook_tags'] as List?)?.map((e) => e.toString()).toList() ?? [],
        logline: (j['logline'] ?? '').toString(),
        goldfinger: (j['goldfinger'] ?? '').toString(),
        openingConflict: (j['opening_conflict'] ?? '').toString(),
      );
}

class FusionProposal {
  final String title;
  final String genre;
  final String logline;
  final String goldfinger;
  final String conflict;
  final String fusionNotes;
  final int? viabilityScore;
  final String riskAudit;

  FusionProposal({
    required this.title,
    required this.genre,
    required this.logline,
    required this.goldfinger,
    required this.conflict,
    required this.fusionNotes,
    this.viabilityScore,
    this.riskAudit = '',
  });

  factory FusionProposal.fromJson(Map<String, dynamic> j) => FusionProposal(
        title: (j['title'] ?? '融合方案').toString(),
        genre: (j['genre'] ?? '网文').toString(),
        logline: (j['logline'] ?? '').toString(),
        goldfinger: (j['goldfinger'] ?? '').toString(),
        conflict: (j['conflict'] ?? '').toString(),
        fusionNotes: (j['fusion_notes'] ?? '').toString(),
        viabilityScore: j['viability_score'] is num ? (j['viability_score'] as num).round() : int.tryParse((j['viability_score'] ?? '').toString()),
        riskAudit: (j['risk_audit'] ?? '').toString(),
      );
}

enum PlatformStyle {
  qidianClassic('qidian_classic', '起点经典慢热', '世界观扎实、伏笔逻辑严谨'),
  fanqieFast('fanqie_fast', '番茄快节奏短句', '三行推进、强钩子、段落极简'),
  feiluCool('feilu_cool', '飞卢极致爽点', '直白暴爽、零拖泥带水'),
  urbanBrainhole('urban_brainhole', '都市脑洞反套路', '清奇切口、反差情绪拉满'),
  fanficImmersion('fanfic_immersion', '同人原著沉浸', '考据严谨、人物不OOC');

  final String key;
  final String label;
  final String desc;
  const PlatformStyle(this.key, this.label, this.desc);
}

class DeAiHit {
  final int line;
  final String match;
  final String tip;
  final String category;
  final String snippet;
  DeAiHit({
    required this.line,
    required this.match,
    required this.tip,
    this.category = '',
    this.snippet = '',
  });
}

class DeAiReport {
  final int score;
  final int totalChars;
  final List<DeAiHit> hits;
  final List<String> structuralWarnings;
  final double avgSentenceLen;
  final double sentenceLenStd;
  final double shortParaRatio;
  final double dialogueRatio;
  DeAiReport({
    required this.score,
    required this.totalChars,
    required this.hits,
    this.structuralWarnings = const [],
    this.avgSentenceLen = 0,
    this.sentenceLenStd = 0,
    this.shortParaRatio = 0,
    this.dialogueRatio = 0,
  });
}

class ComplianceReport {
  final bool passed;
  final List<DeAiHit> hits;
  final List<String> activePoisonRules;
  ComplianceReport({
    required this.passed,
    required this.hits,
    this.activePoisonRules = const [],
  });
}

class SyncedBookReport {
  final int? id;
  final String bookKey;
  final String platform;
  final String bookId;
  final String bookUrl;
  final String title;
  final String author;
  final String category;
  final String coverUrl;
  final String synopsis;
  final String statsText;
  final List<String> tags;
  final int chaptersAnalyzed;
  final String sourceMode;
  final String reportJson;
  final String status;
  final String updatedAt;

  SyncedBookReport({
    this.id,
    required this.bookKey,
    this.platform = 'custom',
    this.bookId = '',
    this.bookUrl = '',
    required this.title,
    this.author = '',
    this.category = '',
    this.coverUrl = '',
    this.synopsis = '',
    this.statsText = '',
    this.tags = const [],
    this.chaptersAnalyzed = 0,
    this.sourceMode = '',
    this.reportJson = '',
    this.status = 'done',
    required this.updatedAt,
  });

  String get resolvedBookUrl {
    final u = bookUrl.trim();
    if (u.isNotEmpty) return u;
    final bid = bookId.trim();
    if (bid.isEmpty) return '';
    if (platform == 'qidian') return 'https://www.qidian.com/book/$bid/';
    if (platform == 'fanqie') return 'https://fanqienovel.com/page/$bid';
    return '';
  }

  factory SyncedBookReport.fromDbMap(Map<String, Object?> m) {
    List<String> parsedTags = [];
    try {
      final raw = (m['tags_json'] as String?) ?? '[]';
      final dec = jsonDecode(raw);
      if (dec is List) {
        parsedTags = dec.map((e) => e.toString()).where((s) => s.trim().isNotEmpty).toList();
      }
    } catch (_) {}
    return SyncedBookReport(
      id: m['id'] as int?,
      bookKey: (m['book_key'] as String?) ?? '',
      platform: (m['platform'] as String?) ?? 'custom',
      bookId: (m['book_id'] as String?) ?? '',
      bookUrl: (m['book_url'] as String?) ?? '',
      title: (m['title'] as String?) ?? '',
      author: (m['author'] as String?) ?? '',
      category: (m['category'] as String?) ?? '',
      coverUrl: (m['cover_url'] as String?) ?? '',
      synopsis: (m['synopsis'] as String?) ?? '',
      statsText: (m['stats_text'] as String?) ?? '',
      tags: parsedTags,
      chaptersAnalyzed: (m['chapters_analyzed'] as int?) ?? 0,
      sourceMode: (m['source_mode'] as String?) ?? '',
      reportJson: (m['report_json'] as String?) ?? '',
      status: (m['status'] as String?) ?? 'done',
      updatedAt: (m['updated_at'] as String?) ?? '',
    );
  }
}

class SyncedWindReport {
  final int? id;
  final String title;
  final String platform;
  final String categoryName;
  final int bookCount;
  final int deconstructedCount;
  final String reportMd;
  final String createdAt;
  final String updatedAt;

  SyncedWindReport({
    this.id,
    required this.title,
    this.platform = 'custom',
    this.categoryName = '',
    this.bookCount = 0,
    this.deconstructedCount = 0,
    this.reportMd = '',
    required this.createdAt,
    required this.updatedAt,
  });

  factory SyncedWindReport.fromDbMap(Map<String, Object?> m) => SyncedWindReport(
        id: m['id'] as int?,
        title: (m['title'] as String?) ?? '',
        platform: (m['platform'] as String?) ?? 'custom',
        categoryName: (m['category_name'] as String?) ?? '',
        bookCount: (m['book_count'] as int?) ?? 0,
        deconstructedCount: (m['deconstructed_count'] as int?) ?? 0,
        reportMd: (m['report_md'] as String?) ?? '',
        createdAt: (m['created_at'] as String?) ?? '',
        updatedAt: (m['updated_at'] as String?) ?? '',
      );
}

class MobileRankList {
  final int? id;
  final String sourceName;
  final String sourceUrl;
  final String platform;
  final int itemCount;
  final String createdAt;

  MobileRankList({
    this.id,
    required this.sourceName,
    this.sourceUrl = '',
    this.platform = 'custom',
    this.itemCount = 0,
    required this.createdAt,
  });

  factory MobileRankList.fromDbMap(Map<String, Object?> m) => MobileRankList(
        id: m['id'] as int?,
        sourceName: (m['source_name'] as String?) ?? '',
        sourceUrl: (m['source_url'] as String?) ?? '',
        platform: (m['platform'] as String?) ?? 'custom',
        itemCount: (m['item_count'] as int?) ?? 0,
        createdAt: (m['created_at'] as String?) ?? '',
      );
}

class MobileRankItem {
  final int? id;
  final int listId;
  final int rankNum;
  final String title;
  final String author;
  final String category;
  final String synopsis;
  final String bookId;
  final String bookUrl;
  final String coverUrl;
  final String statsText;
  final String detailJson;
  final String platform;

  MobileRankItem({
    this.id,
    required this.listId,
    required this.rankNum,
    required this.title,
    this.author = '',
    this.category = '',
    this.synopsis = '',
    this.bookId = '',
    this.bookUrl = '',
    this.coverUrl = '',
    this.statsText = '',
    this.detailJson = '',
    this.platform = 'custom',
  });

  String get resolvedBookUrl {
    final u = bookUrl.trim();
    if (u.isNotEmpty) return u;
    final bid = bookId.trim();
    if (bid.isEmpty) return '';
    if (platform == 'qidian') return 'https://www.qidian.com/book/$bid/';
    if (platform == 'fanqie') return 'https://fanqienovel.com/page/$bid';
    return '';
  }

  factory MobileRankItem.fromDbMap(Map<String, Object?> m, {String fallbackPlatform = 'custom'}) => MobileRankItem(
        id: m['id'] as int?,
        listId: (m['list_id'] as int?) ?? 0,
        rankNum: (m['rank_num'] as int?) ?? 1,
        title: (m['title'] as String?) ?? '',
        author: (m['author'] as String?) ?? '',
        category: (m['category'] as String?) ?? '',
        synopsis: (m['synopsis'] as String?) ?? '',
        bookId: (m['book_id'] as String?) ?? '',
        bookUrl: (m['book_url'] as String?) ?? '',
        coverUrl: (m['cover_url'] as String?) ?? '',
        statsText: (m['stats_text'] as String?) ?? '',
        detailJson: (m['detail_json'] as String?) ?? '',
        platform: ((m['platform'] as String?) ?? '').isNotEmpty ? (m['platform'] as String) : fallbackPlatform,
      );
}

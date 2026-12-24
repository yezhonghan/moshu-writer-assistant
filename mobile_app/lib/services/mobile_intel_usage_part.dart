part of 'mobile_intel_log_service.dart';

/// AI Call & Token Usage Tracking (local SQLite parity with desktop/web backend).
extension MobileIntelUsageExt on MobileIntelLogService {
  static const Map<String, (String label, String category)> _sceneRegistry = {
    'writer.generate': ('正文生成/续写', '写作创作'),
    'writer.generate_expand_outline': ('按纲扩写正文', '写作创作'),
    'writer.generate_continue': ('自然续写正文', '写作创作'),
    'writer.generate_beat_sheet': ('生成本章细纲', '写作创作'),
    'writer.generate_rewrite': ('局部重写/扩写', '写作创作'),
    'writer.plan_beats': ('导演分拍规划', '写作创作'),
    'writer.expand_beat': ('导演单拍扩写', '写作创作'),
    'writer.director_beat_expand': ('导演全章分拍扩写', '写作创作'),
    'writer.beat_variants': ('高潮多版本推演', '写作创作'),
    'writer.beat_de_ai_patch': ('节拍去AI微手术', '写作精修'),
    'writer.scene_state_update': ('场景状态账本更新', '写作创作'),
    'writer.inline_rewrite_variants': ('划词双版本精修', '写作精修'),
    'writer.inline_action': ('划词行内精修', '写作精修'),
    'writer.de_ai_rewrite': ('流式去AI味重写', '写作精修'),
    'writer.slash_beat': ('斜杠节拍快写', '写作创作'),
    'writer.ghost_complete': ('幽灵行内续写', '写作创作'),
    'writer.dialogue_theater': ('小黑屋对话飙戏', '写作创作'),
    'director.critic_audit': ('逻辑官审稿', '审稿闭环'),
    'director.reader_audit': ('挑剔读者审稿', '审稿闭环'),
    'director.voice_audit': ('声纹官审稿', '审稿闭环'),
    'director.surgical_patch': ('审稿团局部精修', '审稿闭环'),
    'director.post_patch_verify': ('补丁后复核校验', '审稿闭环'),
    'project.generate_asset': ('生成立项核心资产', '立项设定'),
    'project.generate_world_bible': ('生成世界观设定', '立项设定'),
    'project.generate_characters': ('生成人物卡矩阵', '立项设定'),
    'project.generate_total_outline': ('生成全书总纲', '立项设定'),
    'project.generate_volume_outlines': ('生成分卷大纲', '立项设定'),
    'project.audit_world': ('世界观排雷审计', '立项设定'),
    'project.extract_style': ('文风指纹提取', '立项设定'),
    'project.generate_chapter_outline': ('生成单章章纲', '立项设定'),
    'project.batch_chapter_outlines': ('批量连续章纲规划', '立项设定'),
    'project.generate_packaging': ('生成书名简介包装', '立项设定'),
    'project.refine_asset': ('设定资产AI微调', '立项设定'),
    'project.revise_asset': ('设定资产流式修订', '立项设定'),
    'project.refine_entity': ('实体设定AI微调', '记忆管理'),
    'project.smart_import': ('导入稿件AI反推立项', '立项设定'),
    'project.chapter_summary': ('章节摘要提炼', '记忆管理'),
    'project.close_loop_audit': ('章节闭环一致性审计', '记忆管理'),
    'project.volume_memory': ('卷级记忆压缩', '记忆管理'),
    'project.extract_from_assets': ('设定集全量实体抽取', '记忆管理'),
    'project.split_scenes': ('章节场景拆解', '写作创作'),
    'project.golden_3_diagnostic': ('黄金三章诊断', '审稿闭环'),
    'project.gacha_generate': ('灵感抽卡生成', '选题策划'),
    'project.gacha_refine': ('灵感抽卡迭代', '选题策划'),
    'project.gacha_consultant': ('策划顾问对话', '选题策划'),
    'project.gacha_crystallize': ('对话结晶立项方案', '选题策划'),
    'deconstruct.chapter_batch': ('章节批量精拆', '拆书分析'),
    'deconstruct.exemplar_select': ('高光范本筛选', '拆书分析'),
    'deconstruct.book_dna': ('全书爆款DNA合成', '拆书分析'),
    'deconstruct.book_dna_merge': ('续拆DNA增量融合', '拆书分析'),
    'trends.wind_report': ('榜单风向总报告', '市场洞察'),
    'trends.drought_insight': ('书荒广场洞察报告', '市场洞察'),
    'trends.draft_benchmark': ('草稿市场对标诊断', '市场洞察'),
    'trends.drought_fusion': ('书荒定向融书选题', '选题策划'),
    'trends.morning_briefing': ('每日主编晨报', '市场洞察'),
    'trends.market_pitch': ('市场卖点切口报告', '市场洞察'),
    'rag.extract_formula': ('桥段公式提取', '参考书库'),
    'rag.fuse_books': ('多书融合选题', '选题策划'),
    'rag.fusion_refine': ('融合方案二次迭代', '选题策划'),
    'rag.chunk_deep_analyze': ('书库切片深度分析', '参考书库'),
    'rag.book_report': ('书库全书技法报告', '参考书库'),
    'rag.embedding_ingest': ('参考书库向量化入库', '向量检索'),
    'rag.embedding_query': ('RAG检索向量编码', '向量检索'),
    'settings.connectivity_test': ('模型连通性校验', '系统测试'),
    'settings.embedding_test': ('向量接口连通性校验', '系统测试'),
  };

  static const double _defaultUsdToCny = 7.2;

  static List<Map<String, dynamic>> defaultLlmPricingRules() {
    Map<String, dynamic> dsFlashPeak() => {
          'enabled': true,
          'mode': 'deepseek_cn_workday',
          'offPeakStart': '00:30',
          'offPeakEnd': '08:30',
          'offPeakRates': {
            'inputPer1M': 1.0,
            'cachedPer1M': 0.02,
            'cacheCreationPer1M': 0.0,
            'outputPer1M': 4.0,
          },
        };
    return [
      {
        'pattern': 'deepseek-flash',
        'label': 'DeepSeek-V4.1-Flash（分时5折）',
        'currency': 'CNY',
        'inputPer1M': 2.0,
        'cachedPer1M': 0.04,
        'cacheCreationPer1M': 0.0,
        'outputPer1M': 8.0,
        'peakSchedule': dsFlashPeak(),
      },
      {
        'pattern': 'deepseek-v4-flash',
        'label': 'DeepSeek-V4-Flash（旧别名·分时5折）',
        'currency': 'CNY',
        'inputPer1M': 2.0,
        'cachedPer1M': 0.04,
        'cacheCreationPer1M': 0.0,
        'outputPer1M': 8.0,
        'peakSchedule': dsFlashPeak(),
      },
      {
        'pattern': 'deepseek-v4-pro',
        'label': 'DeepSeek-V4-Pro（分时5折）',
        'currency': 'CNY',
        'inputPer1M': 9.0,
        'cachedPer1M': 0.30,
        'cacheCreationPer1M': 0.0,
        'outputPer1M': 27.0,
        'peakSchedule': {
          'enabled': true,
          'mode': 'deepseek_cn_workday',
          'offPeakStart': '00:30',
          'offPeakEnd': '08:30',
          'offPeakRates': {
            'inputPer1M': 4.5,
            'cachedPer1M': 0.15,
            'cacheCreationPer1M': 0.0,
            'outputPer1M': 13.5,
          },
        },
      },
      {
        'pattern': 'deepseek-reasoner',
        'label': 'DeepSeek Reasoner（兼容V4-Flash·分时5折）',
        'currency': 'CNY',
        'inputPer1M': 2.0,
        'cachedPer1M': 0.04,
        'cacheCreationPer1M': 0.0,
        'outputPer1M': 8.0,
        'peakSchedule': dsFlashPeak(),
      },
      {
        'pattern': 'deepseek-chat',
        'label': 'DeepSeek Chat（兼容V4-Flash·分时5折）',
        'currency': 'CNY',
        'inputPer1M': 2.0,
        'cachedPer1M': 0.04,
        'cacheCreationPer1M': 0.0,
        'outputPer1M': 8.0,
        'peakSchedule': dsFlashPeak(),
      },
      {
        'pattern': 'qwen-flash',
        'label': '通义 Qwen-Flash（输入长度阶梯）',
        'currency': 'CNY',
        'inputPer1M': 0.15,
        'cachedPer1M': 0.03,
        'cacheCreationPer1M': 0.188,
        'outputPer1M': 1.5,
        'contextTiers': [
          {'label': '≤128K', 'maxPromptTokens': 128000, 'inputPer1M': 0.15, 'cachedPer1M': 0.03, 'cacheCreationPer1M': 0.188, 'outputPer1M': 1.5},
          {'label': '128K–256K', 'maxPromptTokens': 256000, 'inputPer1M': 0.30, 'cachedPer1M': 0.06, 'cacheCreationPer1M': 0.375, 'outputPer1M': 3.0},
          {'label': '256K–1M', 'maxPromptTokens': 1000000, 'inputPer1M': 0.60, 'cachedPer1M': 0.12, 'cacheCreationPer1M': 0.75, 'outputPer1M': 6.0},
        ],
      },
      {
        'pattern': 'qwen-plus',
        'label': '通义 Qwen-Plus（输入长度阶梯）',
        'currency': 'CNY',
        'inputPer1M': 0.8,
        'cachedPer1M': 0.16,
        'cacheCreationPer1M': 1.0,
        'outputPer1M': 2.0,
        'contextTiers': [
          {'label': '≤128K', 'maxPromptTokens': 128000, 'inputPer1M': 0.8, 'cachedPer1M': 0.16, 'cacheCreationPer1M': 1.0, 'outputPer1M': 2.0},
          {'label': '128K–256K', 'maxPromptTokens': 256000, 'inputPer1M': 2.4, 'cachedPer1M': 0.48, 'cacheCreationPer1M': 3.0, 'outputPer1M': 6.0},
          {'label': '256K–1M', 'maxPromptTokens': 1000000, 'inputPer1M': 4.8, 'cachedPer1M': 0.96, 'cacheCreationPer1M': 6.0, 'outputPer1M': 12.0},
        ],
      },
      {'pattern': 'qwen-max', 'label': '通义 Qwen-Max', 'currency': 'CNY', 'inputPer1M': 2.4, 'cachedPer1M': 0.48, 'cacheCreationPer1M': 3.0, 'outputPer1M': 9.6},
      {'pattern': 'qwen-turbo', 'label': '通义 Qwen-Turbo', 'currency': 'CNY', 'inputPer1M': 0.3, 'cachedPer1M': 0.06, 'cacheCreationPer1M': 0.375, 'outputPer1M': 0.6},
      {'pattern': 'qwen3', 'label': '通义 Qwen3', 'currency': 'CNY', 'inputPer1M': 0.8, 'cachedPer1M': 0.16, 'cacheCreationPer1M': 1.0, 'outputPer1M': 2.4},
      {'pattern': 'glm-4-flash', 'label': '智谱 GLM-4-Flash', 'currency': 'CNY', 'inputPer1M': 0.1, 'cachedPer1M': 0.05, 'cacheCreationPer1M': 0.0, 'outputPer1M': 0.1},
      {'pattern': 'glm-4', 'label': '智谱 GLM-4 / Plus', 'currency': 'CNY', 'inputPer1M': 5.0, 'cachedPer1M': 1.0, 'cacheCreationPer1M': 0.0, 'outputPer1M': 5.0},
      {'pattern': 'moonshot', 'label': 'Kimi Moonshot', 'currency': 'CNY', 'inputPer1M': 12.0, 'cachedPer1M': 3.0, 'cacheCreationPer1M': 0.0, 'outputPer1M': 12.0},
      {'pattern': 'kimi', 'label': 'Kimi K2', 'currency': 'CNY', 'inputPer1M': 4.0, 'cachedPer1M': 1.0, 'cacheCreationPer1M': 0.0, 'outputPer1M': 16.0},
      {'pattern': 'doubao', 'label': '豆包 Doubao', 'currency': 'CNY', 'inputPer1M': 0.8, 'cachedPer1M': 0.16, 'cacheCreationPer1M': 0.0, 'outputPer1M': 2.0},
      {'pattern': 'gpt-4o-mini', 'label': 'GPT-4o Mini', 'currency': 'CNY', 'inputPer1M': 1.1, 'cachedPer1M': 0.55, 'cacheCreationPer1M': 0.0, 'outputPer1M': 4.4},
      {'pattern': 'gpt-4o', 'label': 'GPT-4o', 'currency': 'CNY', 'inputPer1M': 18.0, 'cachedPer1M': 9.0, 'cacheCreationPer1M': 0.0, 'outputPer1M': 72.0},
      {'pattern': 'claude-3-7', 'label': 'Claude 3.7 Sonnet', 'currency': 'CNY', 'inputPer1M': 21.6, 'cachedPer1M': 2.16, 'cacheCreationPer1M': 27.0, 'outputPer1M': 108.0},
      {'pattern': 'claude-3-5', 'label': 'Claude 3.5 Sonnet', 'currency': 'CNY', 'inputPer1M': 21.6, 'cachedPer1M': 2.16, 'cacheCreationPer1M': 27.0, 'outputPer1M': 108.0},
      {'pattern': 'gemini-2.5-pro', 'label': 'Gemini 2.5 Pro', 'currency': 'CNY', 'inputPer1M': 9.0, 'cachedPer1M': 2.25, 'cacheCreationPer1M': 0.0, 'outputPer1M': 72.0},
      {'pattern': 'gemini-2.5-flash', 'label': 'Gemini 2.5 Flash', 'currency': 'CNY', 'inputPer1M': 1.1, 'cachedPer1M': 0.28, 'cacheCreationPer1M': 0.0, 'outputPer1M': 4.4},
      {'pattern': 'bge-m3', 'label': 'Embedding (BGE-M3)', 'currency': 'CNY', 'inputPer1M': 0.07, 'cachedPer1M': 0.07, 'cacheCreationPer1M': 0.0, 'outputPer1M': 0.0},
      {'pattern': 'text-embedding', 'label': 'OpenAI Embedding', 'currency': 'CNY', 'inputPer1M': 0.15, 'cachedPer1M': 0.15, 'cacheCreationPer1M': 0.0, 'outputPer1M': 0.0},
    ];
  }

  Future<List<Map<String, dynamic>>> loadLlmPricingRules() async {
    try {
      final raw = await LocalDbService.instance.getSettingValue('llm_pricing_rules_json');
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final valid = decoded
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .where((m) => (m['pattern'] ?? '').toString().trim().isNotEmpty)
              .toList();
          if (valid.isNotEmpty) return valid;
        }
      }
    } catch (_) {}
    return defaultLlmPricingRules();
  }

  Future<List<Map<String, dynamic>>> saveLlmPricingRules(List<dynamic> rules) async {
    final cleaned = rules
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .where((m) => (m['pattern'] ?? '').toString().trim().isNotEmpty)
        .toList();
    await LocalDbService.instance.setSettingValue('llm_pricing_rules_json', jsonEncode(cleaned));
    return cleaned;
  }

  Future<List<Map<String, dynamic>>> resetLlmPricingRules() async {
    await LocalDbService.instance.setSettingValue('llm_pricing_rules_json', '');
    return defaultLlmPricingRules();
  }

  static Map<String, dynamic>? _matchPricingRule(String model, List<Map<String, dynamic>> rules) {
    final low = model.trim().toLowerCase();
    if (low.isEmpty) return null;
    for (final r in rules) {
      if ((r['pattern'] ?? '').toString().trim().toLowerCase() == low) return r;
    }
    Map<String, dynamic>? best;
    int bestLen = -1;
    for (final r in rules) {
      final p = (r['pattern'] ?? '').toString().trim().toLowerCase();
      if (p.isNotEmpty && low.contains(p) && p.length > bestLen) {
        best = r;
        bestLen = p.length;
      }
    }
    return best;
  }

  static int _parseHhmmMinutes(Object? raw, int fallback) {
    final s = (raw ?? '').toString().trim();
    if (s.contains(':')) {
      final parts = s.split(':');
      final h = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      if (h != null && m != null) {
        return h.clamp(0, 23) * 60 + m.clamp(0, 59);
      }
    }
    return fallback;
  }

  static bool _isOffPeakTimestamp(String createdAt, Map<String, dynamic> schedule) {
    if (schedule['enabled'] != true) return false;
    final clean = createdAt.trim().replaceFirst(' ', 'T');
    final dt = DateTime.tryParse(clean.length >= 19 ? clean.substring(0, 19) : clean);
    if (dt == null) return false;
    final mins = dt.hour * 60 + dt.minute;
    final mode = (schedule['mode'] ?? 'deepseek_cn_workday').toString().trim();
    if (mode == 'deepseek_cn_workday') {
      if (dt.weekday == DateTime.saturday || dt.weekday == DateTime.sunday) return true;
      final isPeak = (mins >= 9 * 60 && mins < 12 * 60) || (mins >= 14 * 60 && mins < 18 * 60);
      return !isPeak;
    }
    final startM = _parseHhmmMinutes(schedule['offPeakStart'], 30);
    final endM = _parseHhmmMinutes(schedule['offPeakEnd'], 8 * 60 + 30);
    if (startM <= endM) return mins >= startM && mins < endM;
    return mins >= startM || mins < endM;
  }

  static ({double cost, double cacheSaved, double offPeakSaved, bool matched, String badge}) evaluateCallCostRmb({
    required String model,
    required int promptTokens,
    required int cachedTokens,
    required int cacheCreationTokens,
    required int completionTokens,
    required int reasoningTokens,
    required String createdAt,
    required List<Map<String, dynamic>> rules,
  }) {
    final rule = _matchPricingRule(model, rules);
    if (rule == null) {
      return (cost: 0.0, cacheSaved: 0.0, offPeakSaved: 0.0, matched: false, badge: '');
    }
    final fx = (rule['currency'] ?? 'CNY').toString().toUpperCase() == 'USD' ? _defaultUsdToCny : 1.0;
    final pt = promptTokens < 0 ? 0 : promptTokens;
    final cached = cachedTokens.clamp(0, pt);
    final uncached = pt - cached;
    final cc = cacheCreationTokens < 0 ? 0 : cacheCreationTokens;
    final ct = completionTokens < 0 ? 0 : completionTokens;
    final reas = reasoningTokens.clamp(0, ct);
    final visCt = ct - reas;

    Map<String, dynamic> activeRates = rule;
    final badges = <String>[];
    final rawTiers = rule['contextTiers'];
    if (rawTiers is List && rawTiers.isNotEmpty) {
      final validTiers = rawTiers.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      final bounded = validTiers.where((t) => ((t['maxPromptTokens'] as num?)?.toInt() ?? 0) > 0).toList()
        ..sort((a, b) => (((a['maxPromptTokens'] as num?)?.toInt() ?? 0)).compareTo((b['maxPromptTokens'] as num?)?.toInt() ?? 0));
      final unbounded = validTiers.where((t) => ((t['maxPromptTokens'] as num?)?.toInt() ?? 0) <= 0).toList();
      Map<String, dynamic>? chosen;
      for (final t in bounded) {
        if (pt <= ((t['maxPromptTokens'] as num?)?.toInt() ?? 0)) {
          chosen = t;
          break;
        }
      }
      chosen ??= unbounded.isNotEmpty ? unbounded.first : (bounded.isNotEmpty ? bounded.last : null);
      if (chosen != null) {
        activeRates = chosen;
        final lbl = (chosen['label'] ?? '').toString().trim();
        final mx = (chosen['maxPromptTokens'] as num?)?.toInt() ?? 0;
        badges.add(lbl.isNotEmpty ? lbl : (mx > 0 ? '≤${mx ~/ 1000}K' : '超长上下文'));
      }
    }

    double asD(Object? v) => v is num ? v.toDouble() : (double.tryParse((v ?? '').toString()) ?? 0.0);
    (double, double) ratesCost(Map<String, dynamic> rObj) {
      final inP = (asD(rObj['inputPer1M']) < 0 ? 0.0 : asD(rObj['inputPer1M'])) * fx;
      final caP = (asD(rObj['cachedPer1M']) < 0 ? 0.0 : asD(rObj['cachedPer1M'])) * fx;
      final ccP = (asD(rObj['cacheCreationPer1M']) < 0 ? 0.0 : asD(rObj['cacheCreationPer1M'])) * fx;
      final outP = (asD(rObj['outputPer1M']) < 0 ? 0.0 : asD(rObj['outputPer1M'])) * fx;
      final reasRaw = rObj['reasoningPer1M'];
      final reasP = (reasRaw != null && reasRaw.toString().trim().isNotEmpty)
          ? (asD(reasRaw) < 0 ? 0.0 : asD(reasRaw)) * fx
          : outP;
      final cost = (uncached * inP + cached * caP + cc * ccP + visCt * outP + reas * reasP) / 1000000.0;
      final cSaved = (cached * (inP > caP ? inP - caP : 0.0)) / 1000000.0;
      return (cost, cSaved);
    }

    final (baseCost, baseCacheSaved) = ratesCost(activeRates);
    var finalCost = baseCost;
    var finalCacheSaved = baseCacheSaved;
    var offPeakSaved = 0.0;

    final rawSched = rule['peakSchedule'];
    if (rawSched is Map) {
      final sched = Map<String, dynamic>.from(rawSched);
      if (sched['enabled'] == true) {
        if (_isOffPeakTimestamp(createdAt, sched)) {
          if (sched['offPeakRates'] is Map) {
            final (offC, offCs) = ratesCost(Map<String, dynamic>.from(sched['offPeakRates'] as Map));
            offPeakSaved = baseCost > offC ? baseCost - offC : 0.0;
            finalCost = offC;
            finalCacheSaved = offCs;
          }
          badges.add('空闲时段');
        } else {
          badges.add('高峰时段');
        }
      }
    }
    return (
      cost: finalCost,
      cacheSaved: finalCacheSaved,
      offPeakSaved: offPeakSaved,
      matched: true,
      badge: badges.join(' · '),
    );
  }

  (String code, String label, String category) resolveLlmSceneMeta(String rawScene, String callType) {
    var code = rawScene.trim();
    if (code.isEmpty) {
      code = callType == 'embedding' ? 'rag.embedding' : 'mobile.llm_call';
    }
    if (code.length > 64) code = code.substring(0, 64);
    final hit = _sceneRegistry[code];
    if (hit != null) return (code, hit.$1, hit.$2);
    final pref = code.split('.').first.toLowerCase();
    final cat = switch (pref) {
      'writer' => '写作创作',
      'director' => '审稿闭环',
      'project' => '立项设定',
      'deconstruct' => '拆书分析',
      'trends' => '市场洞察',
      'rag' => '参考书库',
      'settings' => '系统测试',
      _ => '其他调用',
    };
    return (code, code == 'mobile.llm_call' ? '移动端AI调用' : code, cat);
  }

  Future<void> recordLlmUsage({
    required String tier,
    required String model,
    required String callType,
    required int latencyMs,
    int promptTokens = 0,
    int completionTokens = 0,
    int cachedTokens = 0,
    int cacheCreationTokens = 0,
    int reasoningTokens = 0,
    int totalTokens = 0,
    bool usageEstimated = false,
    String rawUsageJson = '',
    String scene = '',
    String sceneDetail = '',
    bool ok = true,
    String errorMsg = '',
  }) async {
    try {
      final db = await readyDb();
      final now = _nowIso();
      final meta = resolveLlmSceneMeta(scene, callType);
      final pt = promptTokens < 0 ? 0 : promptTokens;
      final ct = completionTokens < 0 ? 0 : completionTokens;
      final cached = cachedTokens < 0 ? 0 : cachedTokens;
      final cacheCreate = cacheCreationTokens < 0 ? 0 : cacheCreationTokens;
      final reasoning = reasoningTokens < 0 ? 0 : reasoningTokens;
      final tot = totalTokens > 0 ? totalTokens : (pt + ct);
      final cleanDetail = sceneDetail.trim().length > 160 ? sceneDetail.trim().substring(0, 160) : sceneDetail.trim();
      final cleanErr = MobileIntelLogService.sanitizeLogText(errorMsg, maxLen: 300);
      final cleanRawU = rawUsageJson.trim().length > 600 ? rawUsageJson.trim().substring(0, 600) : rawUsageJson.trim();

      await db.insert('llm_usage_logs', {
        'tier': tier.trim().isEmpty ? 'writer' : tier.trim(),
        'model': model.trim().length > 100 ? model.trim().substring(0, 100) : model.trim(),
        'call_type': callType.trim().isEmpty ? 'chat' : callType.trim(),
        'scene': meta.$1,
        'scene_label': meta.$2,
        'scene_category': meta.$3,
        'scene_detail': cleanDetail,
        'latency_ms': latencyMs < 0 ? 0 : latencyMs,
        'prompt_tokens': pt,
        'completion_tokens': ct,
        'cached_tokens': cached,
        'cache_creation_tokens': cacheCreate,
        'reasoning_tokens': reasoning,
        'total_tokens': tot,
        'usage_estimated': usageEstimated ? 1 : 0,
        'raw_usage_json': cleanRawU,
        'ok': ok ? 1 : 0,
        'error_msg': cleanErr,
        'created_at': now,
      });

      _usageWriteCounter++;
      if (_usageWriteCounter % 100 == 0) {
        await db.execute(
          'DELETE FROM llm_usage_logs WHERE id NOT IN (SELECT id FROM llm_usage_logs ORDER BY id DESC LIMIT 50000)',
        );
      }
    } catch (_) {
      // Never block AI generation on telemetry persistence error
    }
  }

  (String whereSql, List<Object?> args) _buildUsageFilter({
    int? days,
    String startDate = '',
    String endDate = '',
    String model = '',
    String scene = '',
    String category = '',
    String tier = '',
    String status = '',
    String q = '',
  }) {
    final clauses = <String>[];
    final args = <Object?>[];
    if (days != null && days > 0) {
      final now = DateTime.now();
      final base = days == 1 ? now : now.subtract(Duration(days: days - 1));
      final cutoff = '${base.year.toString().padLeft(4, '0')}-${base.month.toString().padLeft(2, '0')}-${base.day.toString().padLeft(2, '0')}T00:00:00';
      clauses.add('created_at >= ?');
      args.add(cutoff);
    }
    if (startDate.trim().isNotEmpty) {
      final sd = startDate.trim().length >= 10 ? startDate.trim().substring(0, 10) : startDate.trim();
      clauses.add('created_at >= ?');
      args.add('${sd}T00:00:00');
    }
    if (endDate.trim().isNotEmpty) {
      final ed = endDate.trim().length >= 10 ? endDate.trim().substring(0, 10) : endDate.trim();
      clauses.add('created_at <= ?');
      args.add('${ed}T23:59:59');
    }
    if (model.trim().isNotEmpty) {
      clauses.add('model = ?');
      args.add(model.trim());
    }
    if (scene.trim().isNotEmpty) {
      clauses.add('scene = ?');
      args.add(scene.trim());
    }
    if (category.trim().isNotEmpty) {
      clauses.add('scene_category = ?');
      args.add(category.trim());
    }
    if (tier.trim().isNotEmpty) {
      clauses.add('tier = ?');
      args.add(tier.trim());
    }
    final st = status.trim().toLowerCase();
    if (st == 'ok' || st == 'success' || st == '1') {
      clauses.add('ok = 1');
    } else if (st == 'error' || st == 'fail' || st == 'failed' || st == '0') {
      clauses.add('ok = 0');
    }
    if (q.trim().isNotEmpty) {
      final like = '%${q.trim()}%';
      clauses.add('(model LIKE ? OR scene LIKE ? OR scene_label LIKE ? OR scene_category LIKE ? OR scene_detail LIKE ? OR error_msg LIKE ?)');
      args.addAll([like, like, like, like, like, like]);
    }
    return (clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}', args);
  }

  Future<Map<String, dynamic>> getLlmMetricsSummary({
    int limit = 100,
    int offset = 0,
    int? days,
    String startDate = '',
    String endDate = '',
    String model = '',
    String scene = '',
    String category = '',
    String tier = '',
    String status = '',
    String q = '',
  }) async {
    final db = await readyDb();
    final safeLimit = limit.clamp(1, 500);
    final safeOffset = offset < 0 ? 0 : offset;
    final (whereSql, args) = _buildUsageFilter(
      days: days,
      startDate: startDate,
      endDate: endDate,
      model: model,
      scene: scene,
      category: category,
      tier: tier,
      status: status,
      q: q,
    );

    final totRows = await db.rawQuery('''
      SELECT
        COUNT(*) AS total_calls,
        COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
        COALESCE(SUM(CASE WHEN ok = 0 THEN 1 ELSE 0 END), 0) AS failed_calls,
        COALESCE(SUM(latency_ms), 0) AS sum_latency_ms,
        COALESCE(SUM(prompt_tokens), 0) AS total_prompt,
        COALESCE(SUM(completion_tokens), 0) AS total_completion,
        COALESCE(SUM(cached_tokens), 0) AS total_cached,
        COALESCE(SUM(cache_creation_tokens), 0) AS total_cache_creation,
        COALESCE(SUM(reasoning_tokens), 0) AS total_reasoning,
        COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens,
        COALESCE(SUM(CASE WHEN usage_estimated = 1 THEN 1 ELSE 0 END), 0) AS estimated_calls
      FROM llm_usage_logs$whereSql
    ''', args);

    final tierRows = await db.rawQuery('''
      SELECT
        COALESCE(NULLIF(tier, ''), 'writer') AS tier,
        COUNT(*) AS calls,
        COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
        COALESCE(SUM(latency_ms), 0) AS total_latency,
        COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
        COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
        COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
        COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
        COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
        COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
      FROM llm_usage_logs$whereSql
      GROUP BY COALESCE(NULLIF(tier, ''), 'writer')
      ORDER BY calls DESC
    ''', args);

    final modelRows = await db.rawQuery('''
      SELECT
        COALESCE(NULLIF(model, ''), '(unknown)') AS model,
        GROUP_CONCAT(DISTINCT tier) AS tiers_csv,
        COUNT(*) AS calls,
        COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
        COALESCE(SUM(latency_ms), 0) AS total_latency,
        COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
        COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
        COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
        COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
        COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
        COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
      FROM llm_usage_logs$whereSql
      GROUP BY COALESCE(NULLIF(model, ''), '(unknown)')
      ORDER BY total_tokens DESC, calls DESC
    ''', args);

    final sceneRows = await db.rawQuery('''
      SELECT
        COALESCE(NULLIF(scene, ''), 'unknown') AS scene,
        COALESCE(MAX(NULLIF(scene_label, '')), COALESCE(NULLIF(scene, ''), '未分类场景')) AS scene_label,
        COALESCE(MAX(NULLIF(scene_category, '')), '其他调用') AS scene_category,
        GROUP_CONCAT(DISTINCT model) AS models_csv,
        COUNT(*) AS calls,
        COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
        COALESCE(SUM(latency_ms), 0) AS total_latency,
        COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
        COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
        COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
        COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
        COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
        COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
      FROM llm_usage_logs$whereSql
      GROUP BY COALESCE(NULLIF(scene, ''), 'unknown')
      ORDER BY total_tokens DESC, calls DESC
    ''', args);

    final catRows = await db.rawQuery('''
      SELECT
        COALESCE(NULLIF(scene_category, ''), '其他调用') AS category,
        COUNT(*) AS calls,
        COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
        COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
        COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
        COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
        COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
        COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
        COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
      FROM llm_usage_logs$whereSql
      GROUP BY COALESCE(NULLIF(scene_category, ''), '其他调用')
      ORDER BY total_tokens DESC, calls DESC
    ''', args);

    final dayRows = await db.rawQuery('''
      SELECT
        substr(created_at, 1, 10) AS day,
        COUNT(*) AS calls,
        COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
        COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
        COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
        COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
        COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
        COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
        COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
      FROM llm_usage_logs$whereSql
      GROUP BY substr(created_at, 1, 10)
      ORDER BY day DESC
      LIMIT 31
    ''', args);

    final optModelRows = await db.rawQuery("SELECT DISTINCT model FROM llm_usage_logs WHERE model != '' ORDER BY model ASC");
    final optSceneRows = await db.rawQuery("SELECT DISTINCT scene, scene_label, scene_category FROM llm_usage_logs WHERE scene != '' ORDER BY scene_category ASC, scene_label ASC");
    final optCatRows = await db.rawQuery("SELECT DISTINCT scene_category FROM llm_usage_logs WHERE scene_category != '' ORDER BY scene_category ASC");
    final optTierRows = await db.rawQuery("SELECT DISTINCT tier FROM llm_usage_logs WHERE tier != '' ORDER BY tier ASC");

    final pageRows = await db.rawQuery('''
      SELECT id, tier, model, call_type, scene, scene_label, scene_category, scene_detail,
             latency_ms, prompt_tokens, completion_tokens, cached_tokens,
             cache_creation_tokens, reasoning_tokens, total_tokens, usage_estimated,
             raw_usage_json, ok, error_msg, created_at
      FROM llm_usage_logs$whereSql
      ORDER BY id DESC
      LIMIT ? OFFSET ?
    ''', [...args, safeLimit, safeOffset]);

    final costRows = await db.rawQuery('''
      SELECT model, scene, substr(created_at, 1, 10) AS day, created_at,
             prompt_tokens, cached_tokens, cache_creation_tokens, completion_tokens, reasoning_tokens
      FROM llm_usage_logs$whereSql
    ''', args);

    int asInt(Object? v) => v is int ? v : int.tryParse((v ?? '').toString()) ?? 0;

    final pricingRules = await loadLlmPricingRules();
    double totalEstCost = 0.0;
    double totalCacheSaved = 0.0;
    double totalOffPeakSaved = 0.0;
    final unmatchedModelsSet = <String>{};
    final costByModel = <String, List<double>>{};
    final costByScene = <String, List<double>>{};
    final costByDay = <String, List<double>>{};

    for (final cr in costRows) {
      final mName = (cr['model'] ?? '').toString().trim().isEmpty ? '(unknown)' : (cr['model'] ?? '').toString();
      final sCode = (cr['scene'] ?? '').toString().trim().isEmpty ? 'unknown' : (cr['scene'] ?? '').toString();
      final dayK = (cr['day'] ?? '').toString();
      final ev = evaluateCallCostRmb(
        model: mName,
        promptTokens: asInt(cr['prompt_tokens']),
        cachedTokens: asInt(cr['cached_tokens']),
        cacheCreationTokens: asInt(cr['cache_creation_tokens']),
        completionTokens: asInt(cr['completion_tokens']),
        reasoningTokens: asInt(cr['reasoning_tokens']),
        createdAt: (cr['created_at'] ?? '').toString(),
        rules: pricingRules,
      );
      if (ev.matched) {
        totalEstCost += ev.cost;
        totalCacheSaved += ev.cacheSaved;
        totalOffPeakSaved += ev.offPeakSaved;
        final bm = costByModel.putIfAbsent(mName, () => [0.0, 0.0, 0.0]);
        bm[0] += ev.cost;
        bm[1] += ev.cacheSaved;
        bm[2] += ev.offPeakSaved;
        final bs = costByScene.putIfAbsent(sCode, () => [0.0, 0.0, 0.0]);
        bs[0] += ev.cost;
        bs[1] += ev.cacheSaved;
        bs[2] += ev.offPeakSaved;
        if (dayK.isNotEmpty) {
          final bd = costByDay.putIfAbsent(dayK, () => [0.0, 0.0, 0.0]);
          bd[0] += ev.cost;
          bd[1] += ev.cacheSaved;
          bd[2] += ev.offPeakSaved;
        }
      } else if (mName.isNotEmpty && mName != '(unknown)') {
        unmatchedModelsSet.add(mName);
      }
    }

    final tot = totRows.isNotEmpty ? totRows.first : const <String, Object?>{};
    final totalCalls = asInt(tot['total_calls']);
    final okCalls = asInt(tot['ok_calls']);
    final failedCalls = asInt(tot['failed_calls']);
    final totalPrompt = asInt(tot['total_prompt']);
    final totalCompletion = asInt(tot['total_completion']);
    final totalCached = asInt(tot['total_cached']);
    final totalCacheCreate = asInt(tot['total_cache_creation']);
    final totalReasoning = asInt(tot['total_reasoning']);
    final totalTokens = asInt(tot['total_tokens']);
    final sumLatency = asInt(tot['sum_latency_ms']);
    final estimatedCalls = asInt(tot['estimated_calls']);

    final byTier = tierRows.map((r) {
      final c = asInt(r['calls']);
      final okC = asInt(r['ok_calls']);
      final pt = asInt(r['prompt_tokens']);
      final cachedT = asInt(r['cached_tokens']);
      return {
        'tier': (r['tier'] ?? 'writer').toString(),
        'calls': c,
        'ok_calls': okC,
        'success_rate': c > 0 ? double.parse((okC / c).toStringAsFixed(4)) : 1.0,
        'avg_latency_ms': c > 0 ? (asInt(r['total_latency']) ~/ c) : 0,
        'prompt_tokens': pt,
        'completion_tokens': asInt(r['completion_tokens']),
        'cached_tokens': cachedT,
        'cache_creation_tokens': asInt(r['cache_creation_tokens']),
        'reasoning_tokens': asInt(r['reasoning_tokens']),
        'total_tokens': asInt(r['total_tokens']),
        'cache_hit_ratio': pt > 0 ? double.parse((cachedT / pt).toStringAsFixed(4)) : 0.0,
      };
    }).toList();

    final byModel = modelRows.map((r) {
      final c = asInt(r['calls']);
      final okC = asInt(r['ok_calls']);
      final pt = asInt(r['prompt_tokens']);
      final cachedT = asInt(r['cached_tokens']);
      final tiers = (r['tiers_csv'] ?? '').toString().split(',').where((x) => x.isNotEmpty).toList();
      final mName = (r['model'] ?? '(unknown)').toString();
      final mc = costByModel[mName];
      return {
        'model': mName,
        'tiers': tiers,
        'calls': c,
        'ok_calls': okC,
        'success_rate': c > 0 ? double.parse((okC / c).toStringAsFixed(4)) : 1.0,
        'avg_latency_ms': c > 0 ? (asInt(r['total_latency']) ~/ c) : 0,
        'prompt_tokens': pt,
        'uncached_prompt_tokens': pt > cachedT ? pt - cachedT : 0,
        'completion_tokens': asInt(r['completion_tokens']),
        'cached_tokens': cachedT,
        'cache_creation_tokens': asInt(r['cache_creation_tokens']),
        'reasoning_tokens': asInt(r['reasoning_tokens']),
        'total_tokens': asInt(r['total_tokens']),
        'cache_hit_ratio': pt > 0 ? double.parse((cachedT / pt).toStringAsFixed(4)) : 0.0,
        'estimated_cost_rmb': mc != null ? double.parse(mc[0].toStringAsFixed(6)) : 0.0,
        'cache_saved_rmb': mc != null ? double.parse(mc[1].toStringAsFixed(6)) : 0.0,
        'off_peak_saved_rmb': mc != null ? double.parse(mc[2].toStringAsFixed(6)) : 0.0,
        'pricing_matched': mc != null,
      };
    }).toList();

    final byScene = sceneRows.map((r) {
      final c = asInt(r['calls']);
      final okC = asInt(r['ok_calls']);
      final pt = asInt(r['prompt_tokens']);
      final cachedT = asInt(r['cached_tokens']);
      final models = (r['models_csv'] ?? '').toString().split(',').where((x) => x.isNotEmpty).toList();
      final sCode = (r['scene'] ?? 'unknown').toString();
      final sc = costByScene[sCode];
      return {
        'scene': sCode,
        'scene_label': (r['scene_label'] ?? '').toString(),
        'scene_category': (r['scene_category'] ?? '其他调用').toString(),
        'models': models,
        'calls': c,
        'ok_calls': okC,
        'success_rate': c > 0 ? double.parse((okC / c).toStringAsFixed(4)) : 1.0,
        'avg_latency_ms': c > 0 ? (asInt(r['total_latency']) ~/ c) : 0,
        'prompt_tokens': pt,
        'uncached_prompt_tokens': pt > cachedT ? pt - cachedT : 0,
        'completion_tokens': asInt(r['completion_tokens']),
        'cached_tokens': cachedT,
        'cache_creation_tokens': asInt(r['cache_creation_tokens']),
        'reasoning_tokens': asInt(r['reasoning_tokens']),
        'total_tokens': asInt(r['total_tokens']),
        'cache_hit_ratio': pt > 0 ? double.parse((cachedT / pt).toStringAsFixed(4)) : 0.0,
        'estimated_cost_rmb': sc != null ? double.parse(sc[0].toStringAsFixed(6)) : 0.0,
      };
    }).toList();

    final byCategory = catRows.map((r) {
      final pt = asInt(r['prompt_tokens']);
      final cachedT = asInt(r['cached_tokens']);
      return {
        'category': (r['category'] ?? '其他调用').toString(),
        'calls': asInt(r['calls']),
        'ok_calls': asInt(r['ok_calls']),
        'prompt_tokens': pt,
        'completion_tokens': asInt(r['completion_tokens']),
        'cached_tokens': cachedT,
        'cache_creation_tokens': asInt(r['cache_creation_tokens']),
        'reasoning_tokens': asInt(r['reasoning_tokens']),
        'total_tokens': asInt(r['total_tokens']),
        'cache_hit_ratio': pt > 0 ? double.parse((cachedT / pt).toStringAsFixed(4)) : 0.0,
      };
    }).toList();

    final byDay = dayRows.reversed.map((r) {
      final pt = asInt(r['prompt_tokens']);
      final cachedT = asInt(r['cached_tokens']);
      final dk = (r['day'] ?? '').toString();
      final dc = costByDay[dk];
      return {
        'day': dk,
        'calls': asInt(r['calls']),
        'ok_calls': asInt(r['ok_calls']),
        'prompt_tokens': pt,
        'completion_tokens': asInt(r['completion_tokens']),
        'cached_tokens': cachedT,
        'cache_creation_tokens': asInt(r['cache_creation_tokens']),
        'reasoning_tokens': asInt(r['reasoning_tokens']),
        'total_tokens': asInt(r['total_tokens']),
        'cache_hit_ratio': pt > 0 ? double.parse((cachedT / pt).toStringAsFixed(4)) : 0.0,
        'estimated_cost_rmb': dc != null ? double.parse(dc[0].toStringAsFixed(6)) : 0.0,
      };
    }).toList();

    final items = pageRows.map((r) {
      final m = Map<String, dynamic>.from(r);
      final ev = evaluateCallCostRmb(
        model: (m['model'] ?? '').toString(),
        promptTokens: asInt(m['prompt_tokens']),
        cachedTokens: asInt(m['cached_tokens']),
        cacheCreationTokens: asInt(m['cache_creation_tokens']),
        completionTokens: asInt(m['completion_tokens']),
        reasoningTokens: asInt(m['reasoning_tokens']),
        createdAt: (m['created_at'] ?? '').toString(),
        rules: pricingRules,
      );
      m['estimated_cost_rmb'] = double.parse(ev.cost.toStringAsFixed(6));
      m['cache_saved_rmb'] = double.parse(ev.cacheSaved.toStringAsFixed(6));
      m['off_peak_saved_rmb'] = double.parse(ev.offPeakSaved.toStringAsFixed(6));
      m['pricing_matched'] = ev.matched;
      m['pricing_badge'] = ev.badge;
      return m;
    }).toList();
    final seenScenes = <String, Map<String, String>>{};
    for (final r in optSceneRows) {
      final sc = (r['scene'] ?? '').toString();
      if (sc.isNotEmpty && !seenScenes.containsKey(sc)) {
        seenScenes[sc] = {
          'scene': sc,
          'label': (r['scene_label'] ?? sc).toString(),
          'category': (r['scene_category'] ?? '其他调用').toString(),
        };
      }
    }

    return {
      'total_calls': totalCalls,
      'total_filtered': totalCalls,
      'ok_calls': okCalls,
      'failed_calls': failedCalls,
      'estimated_calls': estimatedCalls,
      'success_rate': totalCalls > 0 ? double.parse((okCalls / totalCalls).toStringAsFixed(4)) : 1.0,
      'avg_latency_ms': totalCalls > 0 ? (sumLatency ~/ totalCalls) : 0,
      'total_prompt_tokens': totalPrompt,
      'total_uncached_prompt_tokens': totalPrompt > totalCached ? totalPrompt - totalCached : 0,
      'total_completion_tokens': totalCompletion,
      'total_cached_tokens': totalCached,
      'total_cache_creation_tokens': totalCacheCreate,
      'total_reasoning_tokens': totalReasoning,
      'total_tokens': totalTokens,
      'cache_hit_ratio': totalPrompt > 0 ? double.parse((totalCached / totalPrompt).toStringAsFixed(4)) : 0.0,
      'estimated_cost_rmb': double.parse(totalEstCost.toStringAsFixed(6)),
      'cache_saved_rmb': double.parse(totalCacheSaved.toStringAsFixed(6)),
      'off_peak_saved_rmb': double.parse(totalOffPeakSaved.toStringAsFixed(6)),
      'unmatched_models': unmatchedModelsSet.toList()..sort(),
      'by_tier': byTier,
      'by_model': byModel,
      'by_scene': byScene,
      'by_category': byCategory,
      'by_day': byDay,
      'filter_options': {
        'models': optModelRows.map((r) => (r['model'] ?? '').toString()).where((x) => x.isNotEmpty).toList(),
        'scenes': seenScenes.values.toList(),
        'categories': optCatRows.map((r) => (r['scene_category'] ?? '').toString()).where((x) => x.isNotEmpty).toList(),
        'tiers': optTierRows.map((r) => (r['tier'] ?? '').toString()).where((x) => x.isNotEmpty).toList(),
      },
      'items': items,
      'recent': items.take(50).toList(),
      'limit': safeLimit,
      'offset': safeOffset,
    };
  }

  Future<({String filename, String contentType, String content})> exportLlmUsage({
    String fmt = 'csv',
    int? days,
    String startDate = '',
    String endDate = '',
    String model = '',
    String scene = '',
    String category = '',
    String tier = '',
    String status = '',
    String q = '',
    int limit = 20000,
  }) async {
    final db = await readyDb();
    final (whereSql, args) = _buildUsageFilter(
      days: days,
      startDate: startDate,
      endDate: endDate,
      model: model,
      scene: scene,
      category: category,
      tier: tier,
      status: status,
      q: q,
    );
    final rows = await db.rawQuery('''
      SELECT id, created_at, scene_category, scene_label, scene, scene_detail,
             tier, model, call_type, prompt_tokens, cached_tokens,
             cache_creation_tokens, completion_tokens, reasoning_tokens,
             total_tokens, usage_estimated, latency_ms, ok, error_msg
      FROM llm_usage_logs$whereSql
      ORDER BY id DESC
      LIMIT ?
    ''', [...args, limit.clamp(1, 50000)]);

    final ts = _nowIso().replaceAll(':', '').replaceAll('-', '').replaceAll('T', '_');
    if (fmt == 'json') {
      final payload = const JsonEncoder.withIndent('  ').convert({
        'exported_at': _nowIso(),
        'count': rows.length,
        'items': rows,
      });
      return (
        filename: 'moshu_ai_usage_$ts.json',
        contentType: 'application/json; charset=utf-8',
        content: payload,
      );
    }

    String csvCell(Object? v) {
      final s = (v ?? '').toString();
      if (s.contains(',') || s.contains('"') || s.contains('\n') || s.contains('\r')) {
        return '"${s.replaceAll('"', '""')}"';
      }
      return s;
    }

    final sb = StringBuffer('\uFEFF');
    sb.writeln('ID,时间,业务大类,调用场景,场景码,场景明细,档位,模型,调用方式,输入Token(总),未命中缓存输入Token,命中缓存Token,缓存写入Token,输出Token,推理思考Token,总Token,是否估算,耗时(ms),状态,错误信息');
    for (final r in rows) {
      final pt = (r['prompt_tokens'] as num?)?.toInt() ?? 0;
      final cached = (r['cached_tokens'] as num?)?.toInt() ?? 0;
      final ct = (r['completion_tokens'] as num?)?.toInt() ?? 0;
      final tot = (r['total_tokens'] as num?)?.toInt() ?? (pt + ct);
      final line = [
        r['id'],
        r['created_at'],
        r['scene_category'],
        r['scene_label'],
        r['scene'],
        r['scene_detail'],
        r['tier'],
        r['model'],
        r['call_type'],
        pt,
        pt > cached ? pt - cached : 0,
        cached,
        r['cache_creation_tokens'] ?? 0,
        ct,
        r['reasoning_tokens'] ?? 0,
        tot > 0 ? tot : (pt + ct),
        ((r['usage_estimated'] as num?)?.toInt() ?? 0) == 1 ? '是' : '否',
        r['latency_ms'] ?? 0,
        ((r['ok'] as num?)?.toInt() ?? 1) == 1 ? '成功' : '失败',
        r['error_msg'] ?? '',
      ].map(csvCell).join(',');
      sb.writeln(line);
    }
    return (
      filename: 'moshu_ai_usage_$ts.csv',
      contentType: 'text/csv; charset=utf-8',
      content: sb.toString(),
    );
  }

  Future<int> clearLlmMetrics({int? keepDays}) async {
    final db = await readyDb();
    if (keepDays != null && keepDays > 0) {
      final dt = DateTime.now().subtract(Duration(days: keepDays));
      final cutoff = dt.toIso8601String().substring(0, 19);
      return await db.delete('llm_usage_logs', where: 'created_at < ?', whereArgs: [cutoff]);
    }
    return await db.delete('llm_usage_logs');
  }
}

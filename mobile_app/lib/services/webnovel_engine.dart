import 'dart:convert';
import 'dart:math';
import '../models/app_models.dart';

class RawChunk {
  final String chapterTitle;
  final String content;
  final String summary;
  final List<String> tags;
  final Map<String, String> dimensions;

  RawChunk({
    required this.chapterTitle,
    required this.content,
    required this.summary,
    required this.tags,
    this.dimensions = const {},
  });
}

class RagDimension {
  final String key;
  final String label;
  const RagDimension(this.key, this.label);
}

class ParsedChapter {
  final String title;
  final String body;
  ParsedChapter({required this.title, required this.body});
}

class WebnovelEngine {
  static const List<RagDimension> searchDimensions = [
    RagDimension('all', '全部维度'),
    RagDimension('characters', '人物'),
    RagDimension('scene', '场景'),
    RagDimension('action', '打斗'),
    RagDimension('emotion', '情绪'),
    RagDimension('expression', '微表情'),
    RagDimension('plot', '情节'),
    RagDimension('items', '物品'),
    RagDimension('dialogue_style', '台词'),
    RagDimension('sensory', '感官'),
    RagDimension('technique', '技法'),
  ];

  static int countCleanChars(String text) {
    return text.replaceAll(RegExp(r'\s+'), '').length;
  }

  static String formatWebnovelProse(String text) {
    final lines = text.replaceAll('\r\n', '\n').split('\n');
    final cleaned = <String>[];
    for (final raw in lines) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      cleaned.add('\u3000\u3000$t');
    }
    return cleaned.join('\n\n');
  }

  static List<ParsedChapter> splitIntoChapters(String text) {
    final normalized = text.replaceAll('\r\n', '\n');
    final lines = normalized.split('\n');
    final chapterHeader = RegExp(
      r'^\s*(第[零一二三四五六七八九十百千万0-9]+[章节回集卷].*|Chapter\s+\d+.*)$',
      caseSensitive: false,
    );

    final result = <ParsedChapter>[];
    String currentTitle = '第一章';
    final buf = StringBuffer();
    bool foundAnyHeader = false;

    for (final line in lines) {
      if (chapterHeader.hasMatch(line) && line.trim().length <= 45) {
        if (foundAnyHeader || buf.toString().trim().isNotEmpty) {
          final body = buf.toString().trim();
          if (body.isNotEmpty) {
            result.add(ParsedChapter(title: currentTitle, body: body));
          }
          buf.clear();
        }
        currentTitle = line.trim();
        foundAnyHeader = true;
      } else {
        buf.writeln(line);
      }
    }

    final tail = buf.toString().trim();
    if (tail.isNotEmpty) {
      result.add(ParsedChapter(title: currentTitle, body: tail));
    }

    if (result.isEmpty && normalized.trim().isNotEmpty) {
      result.add(ParsedChapter(title: '第一章', body: normalized.trim()));
    }
    return result;
  }

  static List<RawChunk> chunkNovelText(String text, {int targetLen = 900}) {
    final chapters = splitIntoChapters(text);
    final chunks = <RawChunk>[];

    for (final ch in chapters) {
      final paras = ch.body
          .split(RegExp(r'\n+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final buf = StringBuffer();
      for (final p in paras) {
        if (buf.length + p.length > targetLen && buf.isNotEmpty) {
          final chunkStr = buf.toString().trim();
          chunks.add(_buildChunk(ch.title, chunkStr));
          buf.clear();
        }
        if (buf.isNotEmpty) buf.writeln();
        buf.write(p);
      }
      final rem = buf.toString().trim();
      if (rem.isNotEmpty) {
        chunks.add(_buildChunk(ch.title, rem));
      }
    }
    return chunks;
  }

  static RawChunk _buildChunk(String chapterTitle, String content) {
    final tags = <String>[];
    if (RegExp(r'面板|系统|属性|熟练度|经验|觉醒|加点').hasMatch(content)) {
      tags.add('金手指');
    }
    if (RegExp(r'一拳|剑气|轰然|鲜血|灵力|暴退|斩|杀意').hasMatch(content)) {
      tags.add('生死战斗');
    }
    if (RegExp(r'冷笑|区区|蝼蚁|不可能|震惊|哗然|跪').hasMatch(content)) {
      tags.add('打脸装逼');
    }
    if (RegExp(r'“[^”]{4,}”').hasMatch(content)) {
      tags.add('对话博弈');
    }
    if (RegExp(r'秘密|真相|竟然|难道|黑影|诡异|禁忌').hasMatch(content)) {
      tags.add('悬念钩子');
    }
    if (tags.isEmpty) tags.add('剧情推进');

    final preview = content.replaceAll(RegExp(r'\s+'), ' ');
    final summary = preview.length > 90 ? '${preview.substring(0, 90)}...' : preview;

    final dims = <String, String>{};
    if (RegExp(r'冷笑|瞳孔|咬牙|皱眉|脸色|眼神|嘴角|面无表情').hasMatch(content)) {
      dims['expression'] = '神态/微表情刻画';
    }
    if (RegExp(r'一拳|剑气|轰然|暴退|斩|闪避|格挡').hasMatch(content)) {
      dims['action'] = '动作交锋';
    }
    if (RegExp(r'大殿|山谷|密室|演武场|酒楼|黑夜|暴雨|客栈').hasMatch(content)) {
      dims['scene'] = '场景环境';
    }
    if (RegExp(r'长剑|丹药|戒指|灵石|秘籍|法宝|令牌').hasMatch(content)) {
      dims['items'] = '关键物品/宝物';
    }

    return RawChunk(
      chapterTitle: chapterTitle,
      content: content,
      summary: summary,
      tags: tags,
      dimensions: dims,
    );
  }

  static List<String> extractSearchTerms(String query) {
    final q = query.trim();
    if (q.isEmpty) return [];
    final tokens = q
        .split(RegExp(r'[\s,，。；;、]+'))
        .map((e) => e.trim())
        .where((e) => e.length >= 2)
        .toList();
    if (tokens.isEmpty && q.length >= 2) {
      return [q];
    }
    return tokens;
  }

  static double scoreChunk(String query, List<String> terms, RagChunk chunk, {String? dimension}) {
    double score = 0;
    final lowerContent = chunk.content.toLowerCase();
    final lowerTitle = chunk.chapterTitle.toLowerCase();
    final dimsBlob = chunk.dimensions.values.join(' ').toLowerCase();
    if (query.trim().isNotEmpty && lowerContent.contains(query.trim().toLowerCase())) {
      score += 5.0;
    }
    for (final t in terms) {
      final lt = t.toLowerCase();
      if (lowerTitle.contains(lt)) score += 2.5;
      if (chunk.tags.any((tg) => tg.toLowerCase().contains(lt))) score += 2.0;
      if (dimsBlob.contains(lt)) score += 3.0;
      final matches = RegExp(RegExp.escape(lt)).allMatches(lowerContent).length;
      if (matches > 0) {
        score += min(4.0, 1.0 + matches * 0.6);
      }
    }
    if (dimension != null && dimension != 'all') {
      final dv = chunk.dimensions[dimension]?.toLowerCase() ?? '';
      if (dv.isNotEmpty) {
        final hitTerm = terms.any((t) => dv.contains(t.toLowerCase()));
        score += hitTerm ? 6.0 : 2.5;
      }
    }
    return score;
  }

  static Map<String, double> getSceneSamplingParams(String sceneType) {
    const presets = <String, Map<String, double>>{
      'battle': {'temperature': 0.72, 'frequency_penalty': 0.35, 'presence_penalty': 0.25},
      'dialogue': {'temperature': 0.82, 'frequency_penalty': 0.30, 'presence_penalty': 0.25},
      'thrill': {'temperature': 0.78, 'frequency_penalty': 0.32, 'presence_penalty': 0.20},
      'suspense': {'temperature': 0.68, 'frequency_penalty': 0.28, 'presence_penalty': 0.20},
      'daily': {'temperature': 0.80, 'frequency_penalty': 0.25, 'presence_penalty': 0.18},
      'scene': {'temperature': 0.76, 'frequency_penalty': 0.35, 'presence_penalty': 0.25},
      'global': {'temperature': 0.76, 'frequency_penalty': 0.28, 'presence_penalty': 0.20},
    };
    return Map<String, double>.from(presets[sceneType.trim().toLowerCase()] ?? presets['global']!);
  }

  static DeAiReport runDeAiCheck(String text) {
    final blacklistPatterns = <(RegExp, String)>[
      (RegExp(r'指节发白'), '高频AI词冠军：建议改为具体握持力度/青筋/器物反馈'),
      (RegExp(r'不是.{1,15}而是'), '高频AI句式亚军：建议拆成干脆短句或直接陈述'),
      (RegExp(r'并非.{1,15}而是'), '高频AI句式：建议拆成直接动作或判断'),
      (RegExp(r'他顿了顿|她顿了顿'), '高频AI词季军：建议改为具体动作（端茶/抬眼/停步）'),
      (RegExp(r'眼中闪过一丝|眸中闪过一丝'), '套壳神态：建议写具体视线移动或微表情'),
      (RegExp(r'嘴角微微上扬|嘴角微扬|勾起一抹冷笑'), '套壳神态：建议改为人物专属笑法或动作'),
      (RegExp(r'空气仿佛凝固|气氛瞬间压抑'), '万能环境模板：建议改为声音消失/风声/器物细节'),
      (RegExp(r'倒吸一口凉气|全场哗然'), '工具人反应模板：建议写具体配角的动作与台词'),
      (RegExp(r'就在这时|下一刻|与此同时|话音刚落|殊不知'), '过渡副词成瘾：建议用声音打断或物件变化转场'),
      (RegExp(r'微微|缓缓|不由得|不禁|顿时|仿佛|赫然|极其'), '软化副词过量：检查是否可删去直接写动词'),
      (RegExp(r'眼神微眯|双眼微眯|声音低沉|语气平静|毫无波澜'), '面瘫套壳描写：建议用具体手部动作、停顿或环境声替代'),
      (RegExp(r'心中掀起惊涛骇浪|脑海轰然一震|如遭雷击'), '廉价震惊模板：建议写具体呼吸停滞/手抖/器物掉落'),
      (RegExp(r'缓缓吐出一口浊气|深吸一口气|深吸了一口气'), '高频过渡废话：直接切入下一个动作或台词'),
      (RegExp(r'脸色铁青|面色阴沉如水|瞳孔骤缩'), '陈旧反应词：建议替换为下颌绷紧/脚步后撤/指尖敲桌等具体反应'),
    ];
    final psychPatterns = <(RegExp, String)>[
      (RegExp(r'心中暗想|心里暗道|心中暗道|内心暗自|暗自思忖'), '心理直述过重：改为动作、停顿或具体反应'),
      (RegExp(r'感到一阵.{1,8}(愤怒|绝望|恐惧|寒意|窒息|屈辱|震惊|不安)'), '抽象情绪播报：把情绪转化为呼吸/肌肉/器物反馈'),
      (RegExp(r'内心(无比|极其|十分)(激动|震撼|愤怒|冰冷|复杂|平静)'), '抽象情绪标签：删去情绪词直接写动作细节'),
      (RegExp(r'情绪复杂|思绪万千|百感交集|五味杂陈'), '空洞心理套话：改为具体视线落点或下意识动作'),
      (RegExp(r'心中涌起一股|心底泛起一丝|一股难以言喻'), '高频AI心理起手式：改为生理反应或环境反衬'),
    ];
    final endingCliches = [
      RegExp(r'这只是开始'),
      RegExp(r'全新的篇章'),
      RegExp(r'命运的齿轮'),
      RegExp(r'他知道.{0,15}才刚刚开始'),
      RegExp(r'或许这就是'),
    ];

    final cleanChars = countCleanChars(text);
    final dialogueQuoteReg = RegExp(r'[“「][^”」]*[”」]');
    final softeningReg = RegExp(r'微微|缓缓|不由得|不禁|顿时|仿佛|赫然|极其');
    final lines = text.split('\n');
    final hits = <DeAiHit>[];
    final softeningMatches = <(int, String)>[];
    int longParaCount = 0;
    final nonEmptyLines = <(int, String)>[];

    for (int i = 0; i < lines.length; i++) {
      final line = lines[i];
      final narrLine = line.replaceAll(dialogueQuoteReg, '');
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) {
        nonEmptyLines.add((i + 1, trimmed));
        if (trimmed.length > 150 && !trimmed.startsWith('#')) {
          longParaCount++;
        }
      }
      for (final (reg, tip) in blacklistPatterns) {
        if (reg.pattern == softeningReg.pattern) continue;
        final m = reg.firstMatch(line);
        if (m != null) {
          hits.add(DeAiHit(line: i + 1, match: m.group(0) ?? '', tip: tip));
        }
      }
      for (final m in softeningReg.allMatches(narrLine)) {
        softeningMatches.add((i + 1, m.group(0) ?? ''));
      }
      for (final (reg, tip) in psychPatterns) {
        final m = reg.firstMatch(narrLine);
        if (m != null) {
          hits.add(DeAiHit(line: i + 1, match: m.group(0) ?? '', tip: tip));
        }
      }
    }

    final adverbAllowance = max(2, (cleanChars * 2) ~/ 1000);
    if (softeningMatches.length > adverbAllowance) {
      final excess = softeningMatches.sublist(adverbAllowance);
      hits.add(DeAiHit(
        line: excess.first.$1,
        match: excess.first.$2,
        tip: '软化副词过量（超出每千字2次阈值 ${excess.length} 处）：检查是否可删去直接写动词',
      ));
    }

    // Structural Check 1: Consecutive paragraphs starting with same subject (>=3)
    int consecutiveRuns = 0;
    final structuralWarnings = <String>[];
    String prevLead = '';
    int runStartLine = 0;
    int runLen = 0;
    final leadReg = RegExp(r'^(他|她|它|[\u4e00-\u9fff]{2,3})(?=[，。、的把将被在向从往又却只已正刚缓微抬低转看望笑冷沉])');
    for (final (lineNo, stripped) in nonEmptyLines) {
      String lead = '';
      if (!stripped.startsWith('“') && !stripped.startsWith('「') && !stripped.startsWith('#')) {
        final m = leadReg.firstMatch(stripped);
        lead = m?.group(1) ?? '';
      }
      if (lead.isNotEmpty && lead == prevLead) {
        runLen++;
      } else {
        if (runLen >= 3 && prevLead.isNotEmpty) {
          consecutiveRuns++;
          structuralWarnings.add('第 $runStartLine 行起连续 $runLen 段均以「$prevLead」开头，存在排比机器感');
        }
        prevLead = lead;
        runStartLine = lineNo;
        runLen = lead.isNotEmpty ? 1 : 0;
      }
    }
    if (runLen >= 3 && prevLead.isNotEmpty) {
      consecutiveRuns++;
      structuralWarnings.add('第 $runStartLine 行起连续 $runLen 段均以「$prevLead」开头，存在排比机器感');
    }

    // Structural Check 2: Sentence length burstiness, short-para & dialogue ratio
    final sentences = text
        .split(RegExp(r'[。！？…\n]+'))
        .map((s) => s.trim())
        .where((s) => s.length > 1)
        .toList();
    final sentLens = sentences.map((s) => s.length).toList();
    final avgSent = sentLens.isEmpty
        ? 0.0
        : double.parse((sentLens.reduce((a, b) => a + b) / sentLens.length).toStringAsFixed(1));
    double sentStd = 0.0;
    if (sentLens.length >= 2) {
      final variance =
          sentLens.map((x) => (x - avgSent) * (x - avgSent)).reduce((a, b) => a + b) / sentLens.length;
      sentStd = double.parse(sqrt(variance).toStringAsFixed(1));
    }
    if (sentLens.length >= 8 && sentStd < 4.5) {
      structuralWarnings.add('句长过于均匀（均长 $avgSent 字，标准差仅 $sentStd），缺乏长短句错落');
    }

    final shortParas = nonEmptyLines.where((e) => e.$2.length <= 60).length;
    final shortParaRatio = nonEmptyLines.isEmpty
        ? 0.0
        : double.parse((shortParas / nonEmptyLines.length).toStringAsFixed(3));
    int quotedChars = 0;
    for (final m in RegExp(r'[“「]([^”」]*)[”」]').allMatches(text)) {
      quotedChars += (m.group(1) ?? '').length;
    }
    final dialogueRatio = cleanChars == 0
        ? 0.0
        : double.parse(min(1.0, quotedChars / cleanChars).toStringAsFixed(3));

    // Ending clichés in last 10 non-empty lines
    final tailLines = nonEmptyLines.length > 10
        ? nonEmptyLines.sublist(nonEmptyLines.length - 10).map((e) => e.$2).join('\n')
        : nonEmptyLines.map((e) => e.$2).join('\n');
    int endingWarnCount = 0;
    for (final reg in endingCliches) {
      if (reg.hasMatch(tailLines)) {
        endingWarnCount++;
        structuralWarnings.add('章尾命中升华套话（${reg.pattern}），请改为具体动作或台词收尾');
      }
    }

    final penalty = hits.length * 4 +
        longParaCount * 5 +
        endingWarnCount * 15 +
        consecutiveRuns * 6 +
        ((sentLens.length >= 8 && sentStd < 4.5) ? 5 : 0);
    final score = max(0, 100 - penalty);
    return DeAiReport(
      score: score,
      totalChars: cleanChars,
      hits: hits,
      structuralWarnings: structuralWarnings,
      avgSentenceLen: avgSent,
      sentenceLenStd: sentStd,
      shortParaRatio: shortParaRatio,
      dialogueRatio: dialogueRatio,
    );
  }

  static const List<Map<String, Object>> _poisonRulePatterns = [
    {
      'id': 'no_saint',
      'label': '严禁圣母心 / 强行原谅仇人',
      'anti': ['原谅他', '放你一马', '于心不忍', '得饶人处且饶人', '圣母'],
      'rule': '主角面对背叛、陷害或生死仇敌时严禁圣母心泛滥或强行感化放生，必须以牙还牙、利益优先、干脆利落处理。',
    },
    {
      'id': 'high_iq',
      'label': '严禁降智反派与弱智误会',
      'anti': ['找死', '区区蝼蚁', '给我废了他', '不听解释'],
      'rule': '反派与配角必须具备正常逻辑与利益动机，禁止为强行装逼制造降智挑衅或一句话就能说清的弱智误会。',
    },
    {
      'id': 'no_romance',
      'label': '无女主 / 绝不恋爱脑舔狗',
      'anti': ['舔狗', '为了她放弃', '一时心软', '英雄救美'],
      'rule': '全书保持高浓度事业线与升级主线，主角严禁因美色降智、当舔狗或被感情线拖慢核心节奏。',
    },
    {
      'id': 'fast_pacing',
      'label': '拒绝慢热注水 / 黄金开篇快兑现',
      'anti': ['话分两头', '说起这片大陆', '几千年前'],
      'rule': '前3章必须完成世界观切入、核心冲突与金手指首次兑现，严禁大段静态背景说明书和无推进日常水字数。',
    },
    {
      'id': 'no_harem',
      'label': '拒绝无脑种马后宫 / 单女主或纯爽',
      'anti': ['收入后宫', '投怀送抱', '绝色佳人'],
      'rule': '女性角色须有独立弧光与功能价值，严禁见一个收一个的花瓶工具人后宫写法。',
    },
    {
      'id': 'no_suppression',
      'label': '拒绝憋屈压战力 / 爽点延迟不过章',
      'anti': ['忍气吞声', '暂避锋芒', '只能作罢', '暗自发誓'],
      'rule': '主角遭遇打压与羞辱后必须在 1-2 章内完成实质性反击兑现，严禁连续多章吃哑巴亏或人为强行封印战力。',
    },
    {
      'id': 'original_cheat',
      'label': '金手指规则清晰 / 拒绝套壳泛滥系统',
      'anti': ['叮，恭喜宿主', '系统商城无限'],
      'rule': '核心外挂或成长机制必须有清晰的代价、边界与推演逻辑，严禁随口开挂或无代价数值膨胀导致战力崩坏。',
    },
    {
      'id': 'strong_emotion',
      'label': '情绪张力拉满 / 拒绝平淡白开水',
      'anti': ['平静地度过', '无事发生', '转眼过去了几天'],
      'rule': '每章必须锚定一个明确的情绪峰谷（压迫→反杀 / 悬念→反转 / 痛点→共鸣），避免平铺直叙的流水账。',
    },
  ];

  static ComplianceReport runComplianceCheck(
    String text, {
    bool enabled = true,
    String worldBible = '',
    List<String> extraRuleTexts = const [],
  }) {
    if (!enabled) {
      return ComplianceReport(passed: true, hits: []);
    }
    final complianceRules = <(RegExp, String, String)>[
      (RegExp(r'(开膛破肚|碎尸万段|剥皮抽筋|血肉横飞|脑浆迸裂)'), '高危血腥描写', '平台易判定过度血腥，建议改写为侧面动作与压迫感'),
      (RegExp(r'(丰满酥胸|雪白大腿|娇喘连连|春光乍泄|衣衫尽碎)'), '高危擦边描写', '番茄/起点极易触发低俗屏蔽，建议改为眼神或氛围留白'),
      (RegExp(r'(政府腐败|官场黑幕|领导人|体制内黑|影射)'), '涉政/隐喻鉴证红线', '2026平台绝对红线，建议彻底架空'),
      (RegExp(r'(自杀|割腕|跳楼轻生|服毒自尽)'), '自残诱导风险', '建议一笔带过或改用绝境对抗'),
      (RegExp(r'(毒品|冰毒|海洛因|赌博网站|洗钱)'), '违法犯罪细描风险', '避免具体流程细节，使用架空代称'),
      (RegExp(r'(黑帮火拼|社团大哥|收保护费|地下势力|砍手剁脚)'), '黑道文红线', '2026起点绝对红线，建议改为合法商战或正规宗门/武道组织'),
      (RegExp(r'(初中生|高中生|未成年|少女娇躯|萝莉.*亲吻|校服.*诱惑)'), '未成年人保护红线', '2026绝对红线，严禁未成年人任何肢体暧昧/性暗示'),
      (RegExp(r'(教学楼诡异|高中校园.*鬼|初中.*规则怪谈|宿舍午夜敲门)'), '校园灵异红线', '2026绝对红线，禁初高中校园灵异/规则怪谈'),
      (RegExp(r'(屠城|灭绝人类|核平全城|屠杀平民|血流成河.*万)'), '极端灭世屠杀红线', '2026绝对红线，冲突应聚焦敌对势力/反派'),
    ];
    final lines = text.split('\n');
    final hits = <DeAiHit>[];
    for (int i = 0; i < lines.length; i++) {
      final line = lines[i];
      final snippet = line.trim().length > 80 ? line.trim().substring(0, 80) : line.trim();
      for (final (reg, cat, tip) in complianceRules) {
        final m = reg.firstMatch(line);
        if (m != null) {
          hits.add(DeAiHit(
            line: i + 1,
            match: m.group(0) ?? '',
            tip: '$cat：$tip',
            category: cat,
            snippet: snippet,
          ));
        }
      }
    }

    final ruleBlob = '$worldBible\n${extraRuleTexts.join('\n')}';
    final activePoisonSpecs = <Map<String, Object>>[];
    if (ruleBlob.contains('市场读者毒点避坑红线')) {
      for (final spec in _poisonRulePatterns) {
        final lbl = spec['label'] as String;
        final shortLbl = lbl.split(' / ').first.trim();
        if (ruleBlob.contains(lbl) || (shortLbl.isNotEmpty && ruleBlob.contains(shortLbl))) {
          activePoisonSpecs.add(spec);
        }
      }
    }

    if (activePoisonSpecs.isNotEmpty) {
      for (int i = 0; i < lines.length; i++) {
        final line = lines[i];
        final snippet = line.trim().length > 80 ? line.trim().substring(0, 80) : line.trim();
        for (final spec in activePoisonSpecs) {
          final anti = spec['anti'] as List<String>;
          final lbl = spec['label'] as String;
          final rule = spec['rule'] as String;
          for (final kw in anti) {
            if (kw.isNotEmpty && line.contains(kw)) {
              hits.add(DeAiHit(
                line: i + 1,
                match: kw,
                tip: '触发已注入红线「$lbl」：$rule',
                category: '毒点避坑红线',
                snippet: snippet,
              ));
              break;
            }
          }
        }
      }
    }

    return ComplianceReport(
      passed: hits.isEmpty,
      hits: hits,
      activePoisonRules: activePoisonSpecs.map((s) => s['label'] as String).toList(),
    );
  }

  static const List<Map<String, String>> styleSceneMeta = [
    {'key': 'global', 'label': '全局基础与禁忌', 'short': '全局', 'desc': '叙事视角、人味来源、全局句式习惯与禁用词反例'},
    {'key': 'battle', 'label': '战斗 / 打斗交锋', 'short': '战斗', 'desc': '短句密度、重心与招式物理链、受击反馈、杀伐节奏'},
    {'key': 'dialogue', 'label': '群像对话 / 交锋', 'short': '对话', 'desc': '口癖区分、潜台词比例、台词带动作、去“XXX道”'},
    {'key': 'thrill', 'label': '装逼打脸 / 爆发', 'short': '爽点', 'desc': '先抑后扬铺垫、信息差揭晓、旁观者震惊反应链'},
    {'key': 'daily', 'label': '日常过渡 / 发育', 'short': '日常', 'desc': '生活烟火气、舒缓吐槽感、资源收获落袋节奏'},
    {'key': 'suspense', 'label': '悬疑诡异 / 铺垫', 'short': '悬疑', 'desc': '感官细节、信息留白、压迫感递进与章末钩子'},
    {'key': 'scene', 'label': '环境 / 场景描写', 'short': '环境', 'desc': '五感锚点、空间动线、环境与人物交互'},
  ];

  static Map<String, String> parseStyleFingerprint(String raw) {
    final scenes = {for (final m in styleSceneMeta) m['key']!: ''};
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return scenes;
    if (trimmed.startsWith('{')) {
      try {
        final obj = jsonDecode(trimmed);
        if (obj is Map) {
          final Map src = (obj['scenes'] is Map) ? (obj['scenes'] as Map) : obj;
          var matched = false;
          for (final m in styleSceneMeta) {
            final k = m['key']!;
            if (src[k] is String) {
              scenes[k] = src[k] as String;
              matched = true;
            }
          }
          if (matched) return scenes;
        }
      } catch (_) {}
    }
    scenes['global'] = raw;
    return scenes;
  }

  static String serializeStyleFingerprint(Map<String, String> scenes) {
    final clean = {for (final m in styleSceneMeta) m['key']!: (scenes[m['key']!] ?? '').trim()};
    final hasSub = styleSceneMeta.any((m) => m['key'] != 'global' && clean[m['key']!]!.isNotEmpty);
    if (!hasSub) return clean['global'] ?? '';
    return const JsonEncoder.withIndent('  ').convert({'__scene_styles__': true, 'scenes': clean});
  }

  static Map<String, String> parseMultiSceneExtraction(String raw) {
    final scenes = {for (final m in styleSceneMeta) m['key']!: ''};
    final reg = RegExp(r'##\s*\[SCENE:(global|battle|dialogue|thrill|daily|suspense|scene)\][^\n]*\n', caseSensitive: false);
    final matches = reg.allMatches(raw).toList();
    if (matches.isEmpty) {
      scenes['global'] = raw.trim();
      return scenes;
    }
    for (int i = 0; i < matches.length; i++) {
      final key = matches[i].group(1)!.toLowerCase();
      final start = matches[i].end;
      final end = i + 1 < matches.length ? matches[i + 1].start : raw.length;
      if (scenes.containsKey(key)) {
        scenes[key] = raw.substring(start, end).trim();
      }
    }
    return scenes;
  }

  static String inferStyleScene(String hintText) => _inferStyleScene(hintText);

  static String _inferStyleScene(String hintText) {
    final t = hintText;
    if (RegExp(r'战斗|打斗|厮杀|交手|出剑|拳|斩|杀招|围攻|反杀').hasMatch(t)) return 'battle';
    if (RegExp(r'打脸|装逼|震惊|拍卖|比试|大比|揭晓|碾压|逆袭').hasMatch(t)) return 'thrill';
    if (RegExp(r'诡异|悬疑|线索|试探|潜入|暗查|密室|怪谈|压迫').hasMatch(t)) return 'suspense';
    if (RegExp(r'日常|种田|修炼|炼丹|交易|市井|闲聊|复盘|过渡').hasMatch(t)) return 'daily';
    if (RegExp(r'环境|风景|建筑|地貌|氛围|空间|描写').hasMatch(t)) return 'scene';
    if (RegExp(r'对话|谈判|争执|嘴炮|质问|议事').hasMatch(t)) return 'dialogue';
    return 'global';
  }

  static String resolveStyleForScene(String raw, {String styleScene = 'auto', String hintText = ''}) {
    final scenes = parseStyleFingerprint(raw);
    final blocks = <String>[];
    if ((scenes['global'] ?? '').trim().isNotEmpty) {
      blocks.add('【全局基础文风与个人禁忌（必须严格执行）】\n${_clip(scenes['global']!.trim(), 1200)}');
    }
    final target = styleScene == 'auto' ? _inferStyleScene(hintText) : styleScene;
    if (target != 'global' && (scenes[target] ?? '').trim().isNotEmpty) {
      final label = styleSceneMeta.firstWhere((m) => m['key'] == target, orElse: () => {'label': target})['label']!;
      blocks.add('【当前场景专属文风约束：$label（优先严格贴合）】\n${_clip(scenes[target]!.trim(), 1000)}');
    }
    return blocks.join('\n\n');
  }

  static List<Map<String, String>> buildStyleExtractMessages(String samples, {String sceneType = 'all'}) {
    const sys = '你是一位资深网文编辑与文体分析师。请对作者提供的正文样本做工程化量化分析，严禁空洞夸奖。';
    if (sceneType != 'all') {
      final meta = styleSceneMeta.firstWhere((m) => m['key'] == sceneType, orElse: () => {'label': sceneType, 'desc': ''});
      return [
        {'role': 'system', 'content': sys},
        {
          'role': 'user',
          'content':
              '以下是我提供的网文样本。请你只聚焦提取【${meta['label']}】（${meta['desc']}）这一类场景的量化文风指纹：\n1. 【句式与节奏指标（4~6条）】\n2. 【场景技法与人味锚点（3~5条）】\n3. 【本场景禁忌与反例（3条，附反例+改写）】\n\n样本内容：\n${_clip(samples, 5000)}',
        },
      ];
    }
    return [
      {'role': 'system', 'content': sys},
      {
        'role': 'user',
        'content':
            '请严格按以下 7 个场景标题分段输出，作为分场景文风指纹库（每个标题行必须保留 `[SCENE:xxx]` 标记）：\n## [SCENE:global] 全局基础与禁忌\n## [SCENE:battle] 战斗 / 打斗交锋\n## [SCENE:dialogue] 群像对话 / 交锋\n## [SCENE:thrill] 装逼打脸 / 爆发\n## [SCENE:daily] 日常过渡 / 发育\n## [SCENE:suspense] 悬疑诡异 / 铺垫\n## [SCENE:scene] 环境 / 场景描写\n\n样本内容：\n${_clip(samples, 5500)}',
      },
    ];
  }

  static String selectRelevantMarkdownSections(
    String md,
    String queryBlob, {
    int maxChars = 2400,
    List<String> alwaysIncludeHints = const [],
  }) {
    final text = md.trim();
    if (text.isEmpty || text.length <= maxChars) return text;
    final headingReg = RegExp(r'^(#{1,4}\s+.+)$', multiLine: true);
    final matches = headingReg.allMatches(text).toList();
    if (matches.isEmpty) return _clip(text, maxChars);

    final sections = <MapEntry<String, String>>[];
    if (matches.first.start > 0) {
      final pre = text.substring(0, matches.first.start).trim();
      if (pre.isNotEmpty) sections.add(MapEntry('核心概述', pre));
    }
    for (int i = 0; i < matches.length; i++) {
      final end = i + 1 < matches.length ? matches[i + 1].start : text.length;
      final body = text.substring(matches[i].start, end).trim();
      if (body.isNotEmpty) {
        sections.add(MapEntry(matches[i].group(1)!.trim(), body));
      }
    }
    if (sections.length <= 1) return _clip(text, maxChars);

    const stopWords = <String>{
      '我们', '你们', '他们', '自己', '这个', '那个', '什么', '怎么', '一个', '已经',
      '开始', '之后', '之前', '然后', '但是', '因为', '所以', '如果', '只是', '没有',
      '不是', '就是', '这里', '那里', '本章', '章节', '剧情', '核心', '目标', '推进',
      '主角', '镜头', '需要', '可以', '准备', '今夜', '孤身',
    };
    final kwFreq = <String, int>{};
    // Pure-Dart Chinese 2-3 char sliding n-gram + alphanumeric keyword extraction
    for (final m in RegExp(r'[\u4e00-\u9fff]{2,}|[A-Za-z0-9_]{2,}').allMatches(queryBlob)) {
      final run = m.group(0)!;
      if (RegExp(r'^[A-Za-z0-9_]+$').hasMatch(run)) {
        kwFreq[run] = (kwFreq[run] ?? 0) + 1;
        continue;
      }
      if (run.length <= 4 && !stopWords.contains(run)) {
        kwFreq[run] = (kwFreq[run] ?? 0) + 1;
      }
      for (final n in const [3, 2]) {
        if (run.length < n) continue;
        for (int i = 0; i <= run.length - n; i++) {
          final gram = run.substring(i, i + n);
          if (!stopWords.contains(gram)) {
            kwFreq[gram] = (kwFreq[gram] ?? 0) + 1;
          }
        }
      }
    }
    final keywords = kwFreq.keys.toList()
      ..sort((a, b) => (kwFreq[b] ?? 0) != (kwFreq[a] ?? 0)
          ? (kwFreq[b] ?? 0).compareTo(kwFreq[a] ?? 0)
          : b.length.compareTo(a.length));
    final topKeywords = keywords.take(64).toList();

    final scored = <({double score, int idx, String body})>[];
    for (int i = 0; i < sections.length; i++) {
      final h = sections[i].key;
      final b = sections[i].value;
      double sc = 0;
      if (i == 0 || alwaysIncludeHints.any((hint) => h.contains(hint))) {
        sc += 100.0;
      }
      for (final kw in topKeywords) {
        final lenWeight = kw.length >= 3 ? 1.3 : 1.0;
        if (h.contains(kw)) {
          sc += 7.5 * lenWeight;
        } else if (b.contains(kw)) {
          sc += 1.5 * lenWeight;
        }
      }
      scored.add((score: sc, idx: i, body: b));
    }
    scored.sort((a, b) => b.score != a.score ? b.score.compareTo(a.score) : a.idx.compareTo(b.idx));

    final chosen = <({int idx, String body})>[];
    int used = 0;
    for (final item in scored) {
      final remain = maxChars - used;
      if (remain < 80) break;
      final piece = item.body.length <= remain ? item.body : item.body.substring(0, remain);
      chosen.add((idx: item.idx, body: piece));
      used += piece.length + 2;
    }
    chosen.sort((a, b) => a.idx.compareTo(b.idx));
    return chosen.map((e) => e.body).join('\n\n');
  }

  static List<Map<String, String>> buildWriterMessages({
    required NovelProject? project,
    required String mode,
    required PlatformStyle platformStyle,
    required String instruction,
    required String draftText,
    required String chapterOutline,
    required List<RagChunk> referenceChunks,
    required int targetWords,
    required bool includeWorldBible,
    required bool includeCharacters,
    bool includeStyleFingerprint = true,
    String styleScene = 'auto',
    List<VolumeMemory> volumeMemories = const [],
  }) {
    final styleGuide = switch (platformStyle) {
      PlatformStyle.qidianClassic => '【起点经典慢热】世界观扎实、人物有理有据、伏笔草蛇灰线，避免无脑降智。',
      PlatformStyle.fanqieFast => '【番茄快节奏短句】单段不超3行，对话与动作高频推进，每千字一个小冲突，章末强悬念钩子。',
      PlatformStyle.feiluCool => '【飞卢极致爽点】开篇直奔爽点与装逼打脸，节奏极快，零拖泥带水。',
      PlatformStyle.urbanBrainhole => '【都市脑洞反套路】切口清奇、日常反差情绪拉满，对话接地气有梗。',
      PlatformStyle.fanficImmersion => '【同人原著沉浸】严格贴合原著时间线、战力与角色性格，绝不 OOC。',
    };

    final isBeatMode = mode == 'beat_sheet';
    final sb = StringBuffer()
      ..writeln('你是龙空男频资深职业网文作家，严禁使用“嘴角微微上扬、眼中闪过一丝、空气仿佛凝固、不由得”等 AI 套话。')
      ..writeln(styleGuide)
      ..writeln('风格约束仲裁优先级：平台流派 > 专属文风指纹 > 对标指南，冲突时严格以高优先级为准。')
      ..writeln(
        isBeatMode
            ? '本次写作模式：beat_sheet（节拍细纲规划）。严禁撰写连贯小说正文！请仅输出可直接落笔的结构化章节细纲/节拍骨架（含【开篇钩子】【推进节拍】【高潮爽点】【章末悬念】及每拍建议字数，合计对应约 $targetWords 字正文的体量），不要寒暄。'
            : '本次写作模式：$mode，目标输出约 $targetWords 字，直接输出小说正文，不要寒暄。',
      );

    if (project != null) {
      sb.writeln('\n【当前作品】《${project.title}》（${project.genre}）');
      if (project.logline.isNotEmpty) sb.writeln('核心梗：${project.logline}');
      if (includeStyleFingerprint && project.styleFingerprint.isNotEmpty) {
        final resolved = resolveStyleForScene(
          project.styleFingerprint,
          styleScene: styleScene,
          hintText: '$chapterOutline\n$instruction',
        );
        if (resolved.isNotEmpty) sb.writeln('\n$resolved');
      }
      final queryBlob = '$chapterOutline\n${draftText.length > 800 ? draftText.substring(draftText.length - 800) : draftText}\n$instruction';
      if (includeWorldBible && project.worldBible.isNotEmpty) {
        final wb = selectRelevantMarkdownSections(
          project.worldBible,
          queryBlob,
          maxChars: 2600,
          alwaysIncludeHints: const ['核心梗', '金手指', '力量体系', '刻度尺'],
        );
        sb.writeln('\n【世界观相关设定（按需抽取）】\n$wb');
      }
      if (includeCharacters && project.characterMatrix.isNotEmpty) {
        final cm = selectRelevantMarkdownSections(
          project.characterMatrix,
          queryBlob,
          maxChars: 2400,
          alwaysIncludeHints: const ['主角', '核心角色', '男主'],
        );
        sb.writeln('\n【相关人物卡与口癖】\n$cm');
      }
      if (volumeMemories.isNotEmpty) {
        final recentVms = volumeMemories.length > 4
            ? volumeMemories.sublist(volumeMemories.length - 4)
            : volumeMemories;
        sb.writeln('\n【L2 卷级滚动总记忆与未回收伏笔】');
        for (final vm in recentVms) {
          final fs = vm.openForeshadows.trim().isNotEmpty ? ' | 未回收伏笔：${vm.openForeshadows.trim()}' : '';
          sb.writeln('- 第${vm.chapterStart}–${vm.chapterEnd}章：${vm.summary}$fs');
        }
      }
    }

    if (referenceChunks.isNotEmpty) {
      sb.writeln('\n【参考片段（仅学习节奏、爽点与行文质感，严禁照抄人名/剧情）】');
      for (int i = 0; i < referenceChunks.length; i++) {
        final c = referenceChunks[i];
        sb.writeln('参考${i + 1}（《${c.bookTitle}》${c.chapterTitle}）：${_clip(c.content, 700)}');
      }
    }

    final userSb = StringBuffer();
    if (chapterOutline.trim().isNotEmpty) {
      userSb.writeln('【本章细纲】\n${chapterOutline.trim()}\n');
    }
    if (draftText.trim().isNotEmpty) {
      final tail = draftText.length > 1800 ? draftText.substring(draftText.length - 1800) : draftText;
      userSb.writeln('【已有正文末尾】\n$tail\n');
    }
    if (instruction.trim().isNotEmpty) {
      userSb.writeln('【作者指令】\n${instruction.trim()}');
    }
    if (mode != 'beat_sheet') {
      userSb.writeln(
        '\n【落笔前最终校验（最高优先级）】\n'
        '① 字数控制在约 $targetWords 字，不要欠写或严重超写；\n'
        '② 严禁“指节发白/不是……而是……/他顿了顿/眼中闪过一丝/嘴角微微上扬/空气仿佛凝固/倒吸一口凉气/全场哗然/就在这时/下一刻/殊不知”；\n'
        '③ 结尾卡在具体动作、爆点台词或悬念画面，禁止总结升华句。',
      );
    } else {
      userSb.writeln(
        '\n【节拍骨架输出校验（最高优先级）】\n'
        '① 仅输出结构化 Markdown 节拍细纲（推荐 4~6 拍：1.入场困境/信息差 -> 2.试探与拉扯 -> 3.先抑后扬转折 -> 4.高潮爆发 -> 5.章末硬钩子）；\n'
        '② 每拍标明 POV角色、关键动作锚点、信息差变化与目标字数；\n'
        '③ 严禁直接写成连续小说正文！',
      );
    }

    final fallbackPrompt = mode == 'beat_sheet'
        ? '请结合当前世界观、人物设定与前文剧情，为本章设计 4~6 个强冲突推进节拍骨架与章末钩子（不要写正文）。'
        : '请继续撰写下一段正文。';

    return [
      {'role': 'system', 'content': sb.toString()},
      {'role': 'user', 'content': userSb.toString().trim().isEmpty ? fallbackPrompt : userSb.toString()},
    ];
  }

  static String _clip(String s, int maxLen) => s.length <= maxLen ? s : '${s.substring(0, maxLen)}...';
}

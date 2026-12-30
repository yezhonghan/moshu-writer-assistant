import 'dart:convert';
import 'dart:math';
import 'package:flutter/services.dart' show rootBundle;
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
    final normalized = text
        .replaceAll('\r\n', '\n')
        .replaceAll(RegExp(r'[△▲▼▽★☆♥♡♛♕√✔✕✖✦✧※]'), '')
        .replaceAll(RegExp(r'\.{3,}'), '……')
        .replaceAll(RegExp(r'(?<!—)—(?!—)'), '——')
        .replaceAll(
          RegExp(r'(?<=[\u4e00-\u9fff，。！？；：、“”‘’（）])[^\S\r\n]+(?=[\u4e00-\u9fff，。！？；：、“”‘’（）])'),
          '',
        );
    final rawLines = normalized
        .split('\n')
        .map((l) => l.trim().replaceFirst(RegExp(r'^[　\s]+'), ''))
        .where((l) => l.isNotEmpty)
        .toList();
    final stitched = <String>[];
    final headingOrMeta = RegExp(r'^(?:[【\[]|[-*•・#]|第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b)');
    final startsQuoteOrMeta = RegExp(r'^(?:[“「『【\[]|[-*•・#]|第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b)');
    for (final l in rawLines) {
      if (stitched.isNotEmpty &&
          RegExp(r'[，、]$').hasMatch(stitched.last) &&
          !headingOrMeta.hasMatch(stitched.last) &&
          !startsQuoteOrMeta.hasMatch(l)) {
        stitched[stitched.length - 1] = '${stitched.last}$l';
      } else {
        stitched.add(l);
      }
    }
    return stitched.map((t) {
      if (t.startsWith('#') || t.startsWith('——')) return t;
      return '\u3000\u3000$t';
    }).join('\n\n');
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

  static bool _rulesLoaded = false;

  static Map<String, Map<String, double>> _samplingProfiles = {
    'battle': {'temperature': 0.72, 'frequency_penalty': 0.35, 'presence_penalty': 0.25},
    'dialogue': {'temperature': 0.82, 'frequency_penalty': 0.30, 'presence_penalty': 0.25},
    'thrill': {'temperature': 0.78, 'frequency_penalty': 0.32, 'presence_penalty': 0.20},
    'suspense': {'temperature': 0.68, 'frequency_penalty': 0.28, 'presence_penalty': 0.20},
    'daily': {'temperature': 0.80, 'frequency_penalty': 0.25, 'presence_penalty': 0.18},
    'scene': {'temperature': 0.76, 'frequency_penalty': 0.35, 'presence_penalty': 0.25},
    'global': {'temperature': 0.76, 'frequency_penalty': 0.28, 'presence_penalty': 0.20},
  };

  static List<String> _genreTrackOrder = [
    'suspense_mystery',
    'brainhole_farming',
    'history_intrigue',
    'character_romance',
    'urban_brainhole',
    'upgrade_thrill',
  ];

  static Map<String, Map<String, dynamic>> _genreTracks = {
    'suspense_mystery': {
      'label': '悬疑诡异',
      'keywords': ['悬疑', '诡异', '怪谈', '民俗', '克苏鲁', '无限流', '灵异', '推理', '惊悚', '规则', '死亡游戏', '轮回游戏', '规则怪谈', '逃生', '刑侦', '罪案', '密室', '探案'],
      'craft_rule': '【题材看点：悬疑诡异】以感官异常细节、信息严格留白与逻辑推演制造压迫感；禁止爽文式嘴炮说教与廉价“全场震惊”，危险须通过环境异变与规则代价体现。',
      'outline_hint': '控制信息逐步揭露与规则代价递进，严禁过早剧透谜底或强行插入无脑打脸。',
    },
    'brainhole_farming': {
      'label': '全民脑洞/演化',
      'keywords': ['全民', '神域', '神祇', '地仙', '福地', '造化', '体内世界', '洪荒', '种田', '领主', '御兽', '变异', '词条', '演化', '面板', '抽卡', '发育'],
      'craft_rule': '【题材看点：全民脑洞/演化】主打轻快人味、奇观脑洞与高频正向反馈！核心看点是“反常规体系/变异词条/体内演化/经营建设”的具象画面与收益落袋；允许鲜活贴身的心理吐槽与损友互怼；金手指觉醒、变异词条或收益结算时必须用独立短面板块显性呈现（如【词条名：效果/代价】，禁仅用比喻隐写、禁无意义小数堆砌），忌苦大仇深、忌硬套冷血黑市腔。',
      'outline_hint': '按“脑洞/觉醒切入 -> 推演变异或奇观具象化 -> 收益落袋/反差爽感 -> 新演化悬念钩子”推进；允许纯发育脑洞章与轻喜剧日常调剂章，严禁章章硬塞路人降智嘲讽打脸。',
    },
    'history_intrigue': {
      'label': '历史权谋',
      'keywords': ['历史', '架空', '权谋', '朝堂', '谍战', '争霸', '官场', '三国', '汉末', '大明', '大唐', '大宋', '入宋', '宋朝', '北宋', '南宋', '清末'],
      'craft_rule': '【题材看点：历史权谋】严守时代器物、制度与称谓考据，杜绝现代网络热梗；冲突立足派系利益算计与台词潜台词，用蝴蝶效应与局势博弈推进，反派须智商在线。',
      'outline_hint': '围绕利益格局、借势制衡与局势推演拆解镜头，对手必须具备正常政治逻辑。',
    },
    'urban_brainhole': {
      'label': '都市脑洞',
      'keywords': ['都市', '脑洞', '职场', '商战', '文娱', '神豪', '黑科技', '年代', '日常', '鉴宝'],
      'craft_rule': '【题材看点：都市脑洞】扎根现代生活烟火气与真实物价/职场细节；核心看点在于“反常金手指如何改变人与人的利益、地位和情感关系”，节奏轻快有鲜活人味与克制生活吐槽。',
      'outline_hint': '突出接地气现实细节与反常脑洞的反差感，每章落到真实人际/利益变化或生活趣味推进。',
    },
    'character_romance': {
      'label': '情感群像',
      'keywords': ['言情', '甜宠', '轻小说', '宫斗', '宅斗', '治愈', '女频', '恋爱', '现言', '古言'],
      'craft_rule': '【题材看点：情感群像】重人物关系推拉、情绪克制留白与各自独立弧光；用自然的动作反应、视线落点与生活细节承载心动或暗涌，严禁生硬套用粗暴打脸模板。',
      'outline_hint': '聚焦人物立场碰撞、潜台词试探与关系微位移，严禁工具人降智挑衅。',
    },
    'upgrade_thrill': {
      'label': '经典玄幻/升级',
      'keywords': ['玄幻', '仙侠', '高武', '修真', '武道', '系统', '战神', '末世', '科幻', '奇幻', '同人'],
      'craft_rule': '【题材看点：经典玄幻/升级】兼具“清晰成长目标感 + 丰沛情绪张力 + 大场面呼吸感”！允许克制且带人格温度的内心戏与环境烘托，长句蓄势、短句爆破；配角与反派须有真实利益立场，爽点落在实力实质突破、多回合攻防递进与旁人态度被迫转向，杜绝面瘫冷血复读。',
      'outline_hint': '按章节定位灵活选择“蓄势铺垫 / 奇遇突破 / 强强交锋 / 逆袭兑现”，保留层层叠浪的压迫与爆发呼吸感，标注【实质收获点】与【下幕期待钩子】。',
    },
  };

  static Map<String, List<String>> _trackCraftExamples = {};

  static const Set<String> _boundaryFuncChars = {
    '的', '了', '是', '在', '我', '你', '他', '她', '它', '这', '那', '就', '也', '都',
    '还', '又', '把', '被', '给', '对', '和', '与', '或', '而', '但', '且', '很', '太',
    '真', '最', '不', '没', '有', '个', '上', '下', '里', '中', '外', '来', '去', '到',
    '向', '从', '以', '为', '着', '过', '呢', '吧', '吗', '啊', '呀', '哦', '嗯', '嘛',
    '呗', '啦', '地', '得',
  };

  static const Map<String, (double, double, double, String)> _chapterPacingProfiles = {
    '冲突交锋': (0.20, 0.60, 0.20, '快速切入矛盾约 {p} 字 → 核心交锋博弈约 {c} 字 → 结果兑现与钩子约 {h} 字'),
    '脑洞发育': (0.15, 0.65, 0.20, '引出脑洞/词条契机约 {p} 字 → 演化推演与奇观/吐槽反馈约 {c} 字 → 收益落袋与新悬念约 {h} 字'),
    '奇观探索': (0.20, 0.55, 0.25, '切入未知空间/规则约 {p} 字 → 奇观展现与步步试探约 {c} 字 → 异变揭晓与悬念钩子约 {h} 字'),
    '群像日常': (0.25, 0.50, 0.25, '生活/互动起手约 {p} 字 → 性格碰撞与潜台词/损友互怼约 {c} 字 → 暗流伏笔与下章钩子约 {h} 字'),
  };

  static String detectChapterType({
    String chapterOutline = '',
    String extraInstruction = '',
    String genre = '',
  }) {
    final blob = '$chapterOutline\n$extraInstruction'.toLowerCase();
    final g = genre.toLowerCase();
    if (const ['日常', '吃饭', '聚会', '闲聊', '休整', '损友', '感情', '互动', '调剂', '拜访', '回村']
        .any((k) => blob.contains(k))) {
      return '群像日常';
    }
    if (const ['秘境', '遗迹', '禁地', '探索', '怪谈', '规则', '副本', '地宫', '海岛', '星海', '深渊', '调查']
        .any((k) => blob.contains(k))) {
      return '奇观探索';
    }
    if (const ['词条', '变异', '演化', '种田', '福地', '神域', '眷族', '建造', '发育', '炼丹', '推演', '抽卡', '系统']
        .any((k) => blob.contains(k))) {
      return '脑洞发育';
    }
    if (const ['对决', '战斗', '交锋', '追杀', '围攻', '大比', '赌斗', '反杀', '冲突', '审讯', '对峙']
        .any((k) => blob.contains(k))) {
      return '冲突交锋';
    }
    if (const ['全民', '神域', '地仙', '福地', '种田', '领主', '御兽', '造化'].any((k) => g.contains(k))) {
      return '脑洞发育';
    }
    if (const ['悬疑', '诡异', '怪谈', '无限流'].any((k) => g.contains(k))) {
      return '奇观探索';
    }
    return '冲突交锋';
  }

  static List<String> getTrackCraftExamples(String trackKey) {
    return List<String>.from(_trackCraftExamples[trackKey] ?? const []);
  }

  static String _softeningAdverbPattern = r'微微|缓缓|不由得|不禁|顿时|仿佛|赫然|极其';
  static String _softeningAdverbTip = '软化副词过量：检查是否可删去直接写动词（每1000字≤2.5次不计罚）';
  static String _notButPattern = r'不是.{1,15}而是';
  static Map<String, dynamic> _upstreamPlanningRules = {};
  static Map<String, dynamic> _proseNaturalnessRules = {};
  static Map<String, String> _pacingBudgetModes = {};

  static List<(RegExp, String)> _blacklistPatterns = [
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
    (RegExp(r'脸色铁青|面色阴沉如水|瞳孔骤缩'), '陈旧反应词：建议替换为下颌绷紧/脚步后撤/直接开口反击等具体反应'),
    (RegExp(r'像一把钝刀|如同实质|仿佛某种无形的|像在看一个死人|空气中弥漫着'), '新型AI比喻模板：删去抽象比喻，直接写具体动作或感官声响'),
    (RegExp(r'没有[^。！？\n]{1,6}。没有[^。！？\n]{1,6}。只有'), '伪深沉三连短句排比：合并为自然流畅的动作或对话句'),
    (RegExp(r'一丝不易察觉|某种难以名状|一种诡异的默契'), '抽象修饰起手式：直接写具体的视线、手势或停顿'),
    (RegExp(r'搓了搓手指|搓着手指|搓手指'), '高频AI微动作套话：一般人物勿强加习惯性手部小动作，直接用台词或剧情推进替代'),
    (RegExp(r'无边.{0,6}(?:疑惑|震惊|恐惧|怒意|杀意)|极致.{0,6}(?:震惊|愤怒|冷意|压抑)|深入骨髓.{0,6}(?:恐惧|寒意|绝望|不可思议)|瞬间淹没.{0,8}思绪'), '描写用力过猛（抽象叠词）：删去堆砌的抽象形容词，改为具体生理反应或动作'),
    (RegExp(r'[△▲▼▽★☆♥♡♛♕√✔✕✖✦✧※]'), '排版符号滥用：正文中严禁使用非常规装饰符号，改用文字与常规中文标点'),
  ];

  static List<(RegExp, String)> _psychPatterns = [
    (RegExp(r'心中暗想|心里暗道|心中暗道|内心暗自|暗自思忖'), '心理直述过重：改为动作、停顿或具体反应'),
    (RegExp(r'感到一阵.{1,8}(愤怒|绝望|恐惧|寒意|窒息|屈辱|震惊|不安)'), '抽象情绪播报：把情绪转化为呼吸/肌肉/器物反馈'),
    (RegExp(r'内心(无比|极其|十分)(激动|震撼|愤怒|冰冷|复杂|平静)'), '抽象情绪标签：删去情绪词直接写动作细节'),
    (RegExp(r'情绪复杂|思绪万千|百感交集|五味杂陈'), '空洞心理套话：改为具体视线落点或下意识动作'),
    (RegExp(r'心中涌起一股|心底泛起一丝|一股难以言喻'), '高频AI心理起手式：改为生理反应或环境反衬'),
  ];

  static List<RegExp> _endingCliches = [
    RegExp(r'这只是开始'),
    RegExp(r'全新的篇章'),
    RegExp(r'命运的齿轮'),
    RegExp(r'他知道.{0,15}才刚刚开始'),
    RegExp(r'或许这就是'),
    RegExp(r'那一刻.{0,8}突然明白'),
  ];

  static Set<String> _overusedStopPhrases = {
    '没有', '不是', '已经', '一个', '自己', '这个', '那个', '什么', '怎么', '他们',
    '我们', '可以', '因为', '所以', '但是', '不过', '只是', '看着', '说道', '这时候',
    '不知道', '忍不住', '一下子', '这一刻', '一瞬间', '看起来', '好像是', '并没有',
  };

  /// Load Single Source of Truth (`assets/engine_rules.json` synced from `shared/engine_rules.json`).
  static Future<void> ensureRulesLoaded() async {
    if (_rulesLoaded) return;
    try {
      final raw = await rootBundle.loadString('assets/engine_rules.json');
      loadRulesFromJsonString(raw);
      _rulesLoaded = true;
    } catch (_) {
      // Fall back safely to compiled defaults in headless tests or missing asset bundles.
    }
  }

  /// Apply shared engine rules JSON string (also callable directly from unit tests).
  static bool loadRulesFromJsonString(String rawJson) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return false;
      final order = decoded['genre_track_order'];
      if (order is List && order.isNotEmpty) {
        _genreTrackOrder = order.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
      }
      final gTracks = decoded['genre_tracks'];
      if (gTracks is Map && gTracks.isNotEmpty) {
        final next = <String, Map<String, dynamic>>{..._genreTracks};
        for (final entry in gTracks.entries) {
          final k = entry.key.toString();
          final v = entry.value;
          if (v is Map && (v['label'] ?? '').toString().isNotEmpty && (v['craft_rule'] ?? '').toString().isNotEmpty) {
            final kws = v['keywords'] is List ? (v['keywords'] as List).map((e) => e.toString()).toList() : <String>[];
            next[k] = {
              'label': v['label'].toString(),
              'keywords': kws,
              'craft_rule': v['craft_rule'].toString(),
              'outline_hint': (v['outline_hint'] ?? '').toString(),
              'emotion_hint': (v['emotion_hint'] ?? '').toString(),
            };
          }
        }
        _genreTracks = next;
      }
      final sp = decoded['scene_sampling_profiles'];
      if (sp is Map && sp.isNotEmpty) {
        final nextSp = <String, Map<String, double>>{..._samplingProfiles};
        for (final entry in sp.entries) {
          final v = entry.value;
          if (v is Map) {
            nextSp[entry.key.toString().toLowerCase()] = {
              'temperature': (v['temperature'] as num?)?.toDouble() ?? 0.76,
              'frequency_penalty': (v['frequency_penalty'] as num?)?.toDouble() ?? 0.28,
              'presence_penalty': (v['presence_penalty'] as num?)?.toDouble() ?? 0.20,
            };
          }
        }
        _samplingProfiles = nextSp;
      }
      final deAi = decoded['de_ai'];
      if (deAi is Map) {
        final soft = (deAi['softening_adverb_pattern'] ?? '').toString().trim();
        if (soft.isNotEmpty) _softeningAdverbPattern = soft;
        final softTip = (deAi['softening_adverb_tip'] ?? '').toString().trim();
        if (softTip.isNotEmpty) _softeningAdverbTip = softTip;
        final nb = (deAi['not_but_pattern'] ?? '').toString().trim();
        if (nb.isNotEmpty) _notButPattern = nb;
        final upRules = deAi['upstream_planning_rules'];
        if (upRules is Map) {
          _upstreamPlanningRules = Map<String, dynamic>.from(upRules);
          final pbm = upRules['pacing_budget_modes'];
          if (pbm is Map) {
            _pacingBudgetModes = {for (final e in pbm.entries) e.key.toString(): e.value.toString()};
          }
        }
        final pnRules = deAi['prose_naturalness_rules'];
        if (pnRules is Map) {
          _proseNaturalnessRules = Map<String, dynamic>.from(pnRules);
        }
        final bl = deAi['blacklist_patterns'];
        if (bl is List && bl.isNotEmpty) {
          final compiled = <(RegExp, String)>[];
          for (final item in bl) {
            if (item is List && item.length >= 2) {
              try {
                compiled.add((RegExp(item[0].toString()), item[1].toString()));
              } catch (_) {}
            }
          }
          if (compiled.isNotEmpty) _blacklistPatterns = compiled;
        }
        final pt = deAi['psych_tell_patterns'];
        if (pt is List && pt.isNotEmpty) {
          final compiled = <(RegExp, String)>[];
          for (final item in pt) {
            if (item is List && item.length >= 2) {
              try {
                compiled.add((RegExp(item[0].toString()), item[1].toString()));
              } catch (_) {}
            }
          }
          if (compiled.isNotEmpty) _psychPatterns = compiled;
        }
        final ec = deAi['ending_cliches'];
        if (ec is List && ec.isNotEmpty) {
          final compiled = <RegExp>[];
          for (final item in ec) {
            final s = item.toString().trim();
            if (s.isNotEmpty) {
              try {
                compiled.add(RegExp(s));
              } catch (_) {}
            }
          }
          if (compiled.isNotEmpty) _endingCliches = compiled;
        }
        final stops = deAi['overused_stop_phrases'];
        if (stops is List && stops.isNotEmpty) {
          _overusedStopPhrases = stops.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toSet();
        }
      }
      final ex = decoded['positive_craft_examples'];
      if (ex is List && ex.isNotEmpty) {
        final pairs = <(String, String)>[];
        for (final item in ex) {
          if (item is List && item.length >= 2) {
            pairs.add((item[0].toString(), item[1].toString()));
          }
        }
        if (pairs.isNotEmpty) _positiveCraftExamples = pairs;
      }
      final tEx = decoded['track_craft_examples'];
      if (tEx is Map && tEx.isNotEmpty) {
        final nextTEx = <String, List<String>>{..._trackCraftExamples};
        for (final entry in tEx.entries) {
          if (entry.value is List) {
            final list = (entry.value as List)
                .map((e) => e.toString().trim())
                .where((s) => s.isNotEmpty)
                .toList();
            if (list.isNotEmpty) nextTEx[entry.key.toString()] = list;
          }
        }
        _trackCraftExamples = nextTEx;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static Map<String, double> getSceneSamplingParams(String sceneType) {
    return Map<String, double>.from(_samplingProfiles[sceneType.trim().toLowerCase()] ?? _samplingProfiles['global']!);
  }

  static DeAiReport runDeAiCheck(
    String text, {
    String platformStyle = 'qidian_classic',
    List<String> ignoreTerms = const [],
  }) {
    final blacklistPatterns = _blacklistPatterns;
    final psychPatterns = _psychPatterns;
    final endingCliches = _endingCliches;

    final cleanChars = countCleanChars(text);
    final fastMobile = platformStyle == 'fanqie_fast' ||
        platformStyle == 'feilu_cool' ||
        platformStyle == 'urban_brainhole';
    final longParaLimit = fastMobile ? 150 : 220;
    final longParaPenalty = fastMobile ? 5 : 3;
    final dialogueQuoteReg = RegExp(r'[“「][^”」]*[”」]');
    final softeningReg = RegExp(_softeningAdverbPattern);
    final lines = text.split('\n');
    final hits = <DeAiHit>[];
    final softeningMatches = <(int, String)>[];
    int longParaCount = 0;
    final nonEmptyLines = <(int, String)>[];

    final simileReg = RegExp(r'(?:好像|仿佛|宛如|犹如|好似|好比|恰似|(?<![好图塑偶头人录声石像不非])像(?!素|片|机|样|貌))');
    final precExprReg = RegExp(r'\d+(?:\.\d+)?\s*(?:mm|cm|毫米|厘米|微米|度|°)(?:的|之)?(?:微笑|笑意|弧度|嘴角|眉梢|距离|缝隙)');
    final narrationLines = <String>[];
    for (int i = 0; i < lines.length; i++) {
      final line = lines[i];
      final narrLine = line.replaceAll(dialogueQuoteReg, '');
      narrationLines.add(narrLine);
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) {
        nonEmptyLines.add((i + 1, trimmed));
        if (trimmed.length > longParaLimit && !trimmed.startsWith('#')) {
          longParaCount++;
        }
      }
      for (final (reg, tip) in blacklistPatterns) {
        if (reg.pattern == softeningReg.pattern) continue;
        if (reg.pattern == _notButPattern) {
          final clauses = line.split(RegExp(r'[。！？；;\n]+')).where((s) => reg.allMatches(s).length >= 2).toList();
          if (clauses.isNotEmpty) {
            final m = reg.firstMatch(clauses.first);
            hits.add(DeAiHit(line: i + 1, match: m?.group(0) ?? reg.pattern, tip: tip));
          }
          continue;
        }
        final m = reg.firstMatch(line);
        if (m != null) {
          hits.add(DeAiHit(line: i + 1, match: m.group(0) ?? '', tip: tip));
        }
      }
      for (final rawSent in narrLine.split(RegExp(r'[。！？；\n]+'))) {
        final st = rawSent.trim();
        if (st.isEmpty) continue;
        if (st.length <= 90) {
          final simMatches = simileReg.allMatches(st).toList();
          if (simMatches.length >= 2 && (simMatches.last.start - simMatches.first.end) >= 2) {
            hits.add(DeAiHit(line: i + 1, match: '比喻叠用', tip: '同句连续出现多个比喻词：只保留最准、最贴切的一个，其余删掉'));
          }
        }
        final pm = precExprReg.firstMatch(st);
        if (pm != null) {
          hits.add(DeAiHit(line: i + 1, match: pm.group(0) ?? '', tip: '描写用力过猛（过细量词）：改为读者能直观想象的画面或神态反应'));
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

    final adverbAllowance = max(2, (cleanChars * 2.5) ~/ 1000);
    if (softeningMatches.length > adverbAllowance) {
      final excess = softeningMatches.sublist(adverbAllowance);
      hits.add(DeAiHit(
        line: excess.first.$1,
        match: excess.first.$2,
        tip: '$_softeningAdverbTip（超出 ${excess.length} 处）',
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

    final overusedHints = extractOverusedPhrasesLocal(
      text,
      minCount: 3,
      maxItems: 5,
      ignoreTerms: ignoreTerms,
    );
    if (overusedHints.isNotEmpty) {
      structuralWarnings.add('高频复读短语提示（不扣专有名词）：${overusedHints.join('、')}');
    }
    final panelLineReg = RegExp(r'(?:^【.*[:：]|[:：].*%)');
    final quantReg = RegExp(r'(?:[零一二两三四五六七八九十百千半\d]+(?:\.\d+)?(?:个点|根|层|道|遍|秒|分|下|截|手件))|零点[一-九]|0\.\d+');
    final narrBodyBuf = StringBuffer();
    for (final rawL in lines) {
      final t = rawL.trim();
      if (t.isNotEmpty && !panelLineReg.hasMatch(t)) {
        narrBodyBuf.writeln(rawL.replaceAll(dialogueQuoteReg, ''));
      }
    }
    final narrBodyText = narrBodyBuf.toString();
    final narrBodyChars = countCleanChars(narrBodyText);
    final quantMatches = quantReg.allMatches(narrBodyText).map((m) => m.group(0) ?? '').where((s) => s.isNotEmpty).toList();
    final quantPer1k = narrBodyChars == 0 ? 0.0 : (quantMatches.length * 1000 / narrBodyChars);
    final quantFreq = <String, int>{};
    for (final q in quantMatches) { quantFreq[q] = (quantFreq[q] ?? 0) + 1; }
    final repeatedQuants = quantFreq.entries.where((e) => e.value >= 3).map((e) => e.key).toList();
    int quantPenalty = 0;
    if (narrBodyChars >= 200 && (quantPer1k > 10.0 || repeatedQuants.isNotEmpty)) {
      final qParts = <String>[];
      if (quantPer1k > 10.0) {
        qParts.add('叙述区数字/工艺量词密度偏高（${quantMatches.length} 处，约 ${quantPer1k.toStringAsFixed(1)}/千字 > 10）');
        quantPenalty += 3;
      }
      if (repeatedQuants.isNotEmpty) {
        qParts.add('同一数字表达重复≥3次：${repeatedQuants.take(5).join('、')}');
        quantPenalty += 2;
      }
      structuralWarnings.add('量化表达过密提示：${qParts.join('；')}（无关背景建议改为模糊自然表达）');
    }
    final allQuotes = dialogueQuoteReg.allMatches(text).map((m) => (m.group(0) ?? '').replaceAll(RegExp(r'^[“「]|[”」]$'), '')).toList();
    if (allQuotes.length >= 10) {
      final tailParticleReg = RegExp(r'[啊吧呢嘛呀哦嗯啦咯哈嘿唉哎][。！？…”~]*$');
      final pCnt = allQuotes.where((q) => tailParticleReg.hasMatch(q.trim())).length;
      final pRatio = pCnt / allQuotes.length;
      if (pRatio < 0.02) {
        structuralWarnings.add('对白略偏冷硬提示：${allQuotes.length} 处引号对白中句尾语气词仅 $pCnt 处（${(pRatio * 100).toStringAsFixed(1)}%），情绪转折处可自然点缀');
      } else if (pRatio > 0.35) {
        structuralWarnings.add('语气词过密提示：${allQuotes.length} 处引号对白中句尾语气词达 $pCnt 处（${(pRatio * 100).toStringAsFixed(1)}%），多数台词可干净直说');
      }
    }
    const legitAbab = {'黑红','火红','雪白','金黄','漆黑','冰凉','滚烫','通红','惨白','干爽','亮堂','碧绿','湛蓝','乌黑','粉红','笔直','锃亮','滚圆','哗啦','滴答','叮当','咔嚓','轰隆','扑通','嘀嗒'};
    final adjDupReg = RegExp(r'([\u4e00-\u9fff]{2})\1');
    final dupTypos = <String>[];
    for (final m in adjDupReg.allMatches(text)) {
      final w = m.group(1) ?? '';
      if (w.length == 2 && !legitAbab.contains(w) && w[0] != w[1] && !dupTypos.contains('$w$w')) {
        dupTypos.add('$w$w');
      }
    }
    if (dupTypos.isNotEmpty) {
      structuralWarnings.add('疑似相邻叠词笔误：${dupTypos.take(5).join('、')}（请人工核对删重）');
    }

    int antiStiffPenalty = 0;
    if (cleanChars >= 30 && nonEmptyLines.length >= 2) {
      final fixedConjReg = RegExp(
        r'(?:不是[^。！？\n]{1,25}?而是|不是[^。！？\n]{1,20}?(?<!而)是|并非[^。！？\n]{1,25}?而是|不仅[^。！？\n]{1,25}?而且|不但[^。！？\n]{1,25}?而且|虽然[^。！？\n]{1,25}?但是|一方面[^。！？\n]{1,25}?另一方面)',
      );
      final conjLines = <int>[];
      for (int i = 0; i < narrationLines.length; i++) {
        for (final _ in fixedConjReg.allMatches(narrationLines[i])) {
          conjLines.add(i + 1);
        }
      }
      final conjThreshold = cleanChars <= 3000 ? 3 : 5;
      if (conjLines.length >= conjThreshold) {
        structuralWarnings.add(
          '固定关联词句式偏密（共 ${conjLines.length} 处，如第 ${conjLines.take(5).join(', ')} 行），建议减少“不是…而是/虽然…但是”直接陈述动作',
        );
        antiStiffPenalty += 3;
      }

      final exemptCtxReg = RegExp(r'(?:系统|面板|属性|任务|技能|词条|状态|结算|弹幕|评论|论坛|聊天|微信|短信|电话|群聊|屏幕)');
      final kvLineReg = RegExp(r'^[^“”「」\"' "'" r'。！？，,]{1,16}[：:]\s*(?![“「])\S+');
      final pureShortDlgReg = RegExp(r'^(?:[\u4e00-\u9fffA-Za-z0-9]{1,5}[说道问喊答叫笑冷哼]?[：:∶])?[“「][^”」]{1,30}[”」]$');
      final enPunctReg = RegExp(r'(?<=[\u4e00-\u9fff])[,\.!?;:\(\)"' "'" r']|[,\.!?;:\(\)"' "'" r'](?=[\u4e00-\u9fff])');
      final innerSpaceReg = RegExp(r'(?<=[\u4e00-\u9fff，。！？；：、“”‘’（）])[^\S\r\n]+(?=[\u4e00-\u9fff，。！？；：、“”‘’（）])');
      final unquotedCueReg = RegExp(
        r'(?:(?:说道|问道|喊道|喝道|骂道|答道)[：:∶]?(?![\s]*[“「])(?![，。！？\s]*$)(?![，。！？])[^，。！？\n“「]{1,12}|(?:低声|小声|冷声|大声|轻声|笑着|冷笑着)说(?![了着完过出得起去来道])[：:∶]?(?![\s]*[“「])(?![，。！？\s]*$)(?![，。！？])[^，。！？\n“「]{1,12}|说[：:](?![\s]*[“「]|$))',
      );
      final dividerReg = RegExp(r'^(?:[-*_~=—·•]{3,}|…{2,}|……+)$');
      final headingReg = RegExp(r'^第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b');

      String shapeKey(String s) => s.trim().replaceAll(RegExp(r'[一二三四五六七八九十百千万两0-9]+'), 'N');
      bool isExemptCtx(int pos, String txt) {
        if ((txt.startsWith('【') && txt.endsWith('】')) || exemptCtxReg.hasMatch(txt)) return true;
        final lo = max(0, pos - 4);
        for (int k = lo; k < pos; k++) {
          if (exemptCtxReg.hasMatch(nonEmptyLines[k].$2)) return true;
        }
        return false;
      }

      final flaggedSubjLines = <int>{};
      for (final w in structuralWarnings) {
        final m = RegExp(r'^第 (\d+) 行起连续').firstMatch(w);
        if (m != null) flaggedSubjLines.add(int.parse(m.group(1)!));
      }

      final kvRun = <(int, String)>[];
      final dlgRun = <(int, String)>[];
      var parRun = <(int, String)>[];
      final fragRun = <(int, String)>[];
      bool kvWarned = false;
      bool dlgWarned = false;
      bool parWarned = false;
      bool fragWarned = false;
      final brokenWrapLines = <int>[];
      final enPunctLines = <int>[];
      final innerSpaceLines = <int>[];
      final quoteIssueLines = <int>[];
      final dividerStyles = <String, int>{};
      final asciiEllipsisLines = <int>[];
      int dashTotal = 0;
      final singleDashLines = <int>[];

      for (int neIdx = 0; neIdx < nonEmptyLines.length; neIdx++) {
        final (lnNo, stripped) = nonEmptyLines[neIdx];
        final rawLn = lines[lnNo - 1];
        final isHeading = stripped.startsWith('#') || (stripped.length <= 40 && headingReg.hasMatch(stripped));
        final isDivider = dividerReg.hasMatch(stripped);
        final isExempt = isExemptCtx(neIdx, stripped);

        if (isDivider) {
          final key = stripped.length >= 3 ? stripped.substring(0, 3) : stripped;
          dividerStyles[key] = (dividerStyles[key] ?? 0) + 1;
          kvRun.clear(); dlgRun.clear(); parRun.clear(); fragRun.clear();
          continue;
        }
        if (isHeading) {
          kvRun.clear(); dlgRun.clear(); parRun.clear(); fragRun.clear();
          continue;
        }

        if (kvLineReg.hasMatch(stripped) && !isExempt) {
          kvRun.add((lnNo, stripped));
        } else {
          if (kvRun.length >= 5 && !kvWarned) {
            structuralWarnings.add('第 ${kvRun.first.$1}~${kvRun.last.$1} 行出现大段非面板参数/清单罗列，建议只留剧情关键信息并融入动作对话');
            antiStiffPenalty += 4;
            kvWarned = true;
          }
          kvRun.clear();
        }

        if (pureShortDlgReg.hasMatch(stripped) && !isExempt) {
          dlgRun.add((lnNo, stripped));
        } else {
          if (dlgRun.length >= 6 && !dlgWarned) {
            structuralWarnings.add('第 ${dlgRun.first.$1}~${dlgRun.last.$1} 行连续 ${dlgRun.length} 段纯短对白缺动作/神态/场景穿插，建议长短结合并用动作衔接');
            antiStiffPenalty += 4;
            dlgWarned = true;
          }
          dlgRun.clear();
        }

        if (!stripped.startsWith('“') && !stripped.startsWith('「') && !stripped.startsWith('『') &&
            stripped.length <= 65 && !isExempt && !kvLineReg.hasMatch(stripped)) {
          final sk = shapeKey(stripped);
          final prevSk = parRun.isNotEmpty ? shapeKey(parRun.last.$2) : '';
          final sameShape = parRun.isNotEmpty &&
              sk.length >= 6 &&
              prevSk.length >= 6 &&
              (sk.substring(0, 3) == prevSk.substring(0, 3) || sk.substring(sk.length - 4) == prevSk.substring(prevSk.length - 4));
          if (parRun.isEmpty || sameShape) {
            parRun.add((lnNo, stripped));
          } else {
            if (parRun.length >= 3 && !parWarned && !flaggedSubjLines.contains(parRun.first.$1)) {
              structuralWarnings.add('第 ${parRun.first.$1}~${parRun.last.$1} 行连续 ${parRun.length} 段短句结构高度重复，建议“一略一详”合并并融入场景动作');
              antiStiffPenalty += 4;
              parWarned = true;
            }
            parRun = [(lnNo, stripped)];
          }
        } else {
          if (parRun.length >= 3 && !parWarned && !flaggedSubjLines.contains(parRun.first.$1)) {
            structuralWarnings.add('第 ${parRun.first.$1}~${parRun.last.$1} 行连续 ${parRun.length} 段短句结构高度重复，建议“一略一详”合并并融入场景动作');
            antiStiffPenalty += 4;
            parWarned = true;
          }
          parRun.clear();
        }

        final coreFrag = stripped.replaceAll(RegExp(r'[\s，。！？；：、“”‘’（）—…]'), '');
        if (!stripped.startsWith('“') && !stripped.startsWith('「') && !stripped.startsWith('『') &&
            !stripped.startsWith('-') && !stripped.startsWith('*') && !stripped.startsWith('•') &&
            !stripped.startsWith('・') && !stripped.startsWith('【') && !stripped.startsWith('[') &&
            !isExempt && !kvLineReg.hasMatch(stripped) &&
            coreFrag.isNotEmpty && coreFrag.length <= 4 && stripped.endsWith('。')) {
          fragRun.add((lnNo, stripped));
        } else {
          if (fragRun.length >= 3 && !fragWarned) {
            structuralWarnings.add('第 ${fragRun.first.$1}~${fragRun.last.$1} 行连续 ${fragRun.length} 段仅三五字碎片断行，建议合并为完整句段');
            antiStiffPenalty += 3;
            fragWarned = true;
          }
          fragRun.clear();
        }

        dashTotal += RegExp(r'——').allMatches(stripped).length;
        if (RegExp(r'(?<!—)—(?!—)').hasMatch(stripped)) singleDashLines.add(lnNo);
        if (RegExp(r'\.{3,}|。{3,}').hasMatch(stripped)) asciiEllipsisLines.add(lnNo);
        if (unquotedCueReg.hasMatch(stripped)) quoteIssueLines.add(lnNo);

        final strippedNoDots = stripped.replaceAll(RegExp(r'\.{2,}'), '');
        final enHits = enPunctReg.allMatches(strippedNoDots).map((m) => m.group(0) ?? '').where((m) => !(m == '.' && RegExp(r'^\d+\.\s').hasMatch(strippedNoDots))).toList();
        if (enHits.isNotEmpty && !isExempt) enPunctLines.add(lnNo);
        if (innerSpaceReg.hasMatch(rawLn.replaceFirst(RegExp(r'^[ \t\u3000]+'), ''))) {
          innerSpaceLines.add(lnNo);
        }

        if (neIdx < nonEmptyLines.length - 1 &&
            !isExempt &&
            !kvLineReg.hasMatch(stripped) &&
            !stripped.startsWith('-') && !stripped.startsWith('*') && !stripped.startsWith('•') &&
            !stripped.startsWith('・') && !stripped.startsWith('>') && !stripped.startsWith('【') &&
            !stripped.startsWith('[') &&
            RegExp(r'[，,、]$').hasMatch(stripped)) {
          brokenWrapLines.add(lnNo);
        }
      }

      if (kvRun.length >= 5 && !kvWarned) {
        structuralWarnings.add('第 ${kvRun.first.$1}~${kvRun.last.$1} 行出现大段非面板参数/清单罗列，建议只留剧情关键信息并融入动作对话');
        antiStiffPenalty += 4;
      }
      if (dlgRun.length >= 6 && !dlgWarned) {
        structuralWarnings.add('第 ${dlgRun.first.$1}~${dlgRun.last.$1} 行连续 ${dlgRun.length} 段纯短对白缺动作/神态/场景穿插，建议长短结合并用动作衔接');
        antiStiffPenalty += 4;
      }
      if (parRun.length >= 3 && !parWarned && !flaggedSubjLines.contains(parRun.first.$1)) {
        structuralWarnings.add('第 ${parRun.first.$1}~${parRun.last.$1} 行连续 ${parRun.length} 段短句结构高度重复，建议“一略一详”合并并融入场景动作');
        antiStiffPenalty += 4;
      }
      if (fragRun.length >= 3 && !fragWarned) {
        structuralWarnings.add('第 ${fragRun.first.$1}~${fragRun.last.$1} 行连续 ${fragRun.length} 段仅三五字碎片断行，建议合并为完整句段');
        antiStiffPenalty += 3;
      }

      final lastEndsClean = nonEmptyLines.isNotEmpty && RegExp(r'[。！？…”’」』]$').hasMatch(nonEmptyLines.last.$2);
      final bodyForQuotes = (!lastEndsClean && nonEmptyLines.length > 1)
          ? nonEmptyLines.sublist(0, nonEmptyLines.length - 1).map((e) => e.$2).join('\n')
          : text;
      final openCnQ = '“'.allMatches(bodyForQuotes).length;
      final closeCnQ = '”'.allMatches(bodyForQuotes).length;
      final openJpQ = '「'.allMatches(bodyForQuotes).length;
      final closeJpQ = '」'.allMatches(bodyForQuotes).length;
      if ((openCnQ != closeCnQ || openJpQ != closeJpQ) && quoteIssueLines.isEmpty && nonEmptyLines.isNotEmpty) {
        quoteIssueLines.add(nonEmptyLines.first.$1);
      }

      final dashPerK = dashTotal * 1000.0 / max(1, cleanChars);
      if ((dashTotal >= 5 && dashPerK >= 2.5) || singleDashLines.isNotEmpty) {
        structuralWarnings.add('破折号使用偏多/不规范（“——”共 $dashTotal 处），普通停顿请改用逗号句号');
        antiStiffPenalty += 3;
      }
      if (quoteIssueLines.isNotEmpty) {
        structuralWarnings.add('对话标点或换段异常（第 ${quoteIssueLines.take(4).join(', ')} 行）：请给台词补齐双引号并保证说话人转换另起段');
        antiStiffPenalty += 3;
      }
      if (enPunctLines.length + innerSpaceLines.length >= 2) {
        structuralWarnings.add('排版标点不统一：存在中文语境混用英文半角标点或句中夹杂空格，请统一为全角标点并清空格');
        antiStiffPenalty += 3;
      }
      if (brokenWrapLines.isNotEmpty) {
        structuralWarnings.add('疑似“乱分行”（第 ${brokenWrapLines.take(4).join(', ')} 行以逗号/顿号断行）：完整一句话请放在同一段');
        antiStiffPenalty += 3;
      }
      if (dividerStyles.length > 1 || asciiEllipsisLines.length >= 2) {
        structuralWarnings.add('转场分隔线风格不统一或省略号格式异常（请统一分隔线并使用中文“……”）');
        antiStiffPenalty += 2;
      }

      // v4.2 de-AI parity checks (warning-level, zero double-penalizing blacklist hits)
      final clusteredPunctReg = RegExp(r'[，。；：、]{2,}|[，；：、][！？]|[！？][，；：、]|[！？]{3,}');
      final clusteredLines = <int>[];
      for (int i = 0; i < lines.length; i++) {
        final rawLine = lines[i].trim();
        if (rawLine.isEmpty || dividerReg.hasMatch(rawLine)) continue;
        if (clusteredPunctReg.hasMatch(rawLine)) clusteredLines.add(i + 1);
      }
      if (clusteredLines.isNotEmpty) {
        structuralWarnings.add('标点叠用/误连（第 ${clusteredLines.take(4).join(', ')} 行）：请清理连续重复或混杂标点');
        antiStiffPenalty += 2;
      }

      final narrJoined = narrationLines.join('\n');
      final tradCunReg = RegExp(r'[一二三四五六七八九十两半]寸');
      final cunMatches = tradCunReg.allMatches(narrJoined).map((m) => m.group(0) ?? '').toList();
      final blMatchedText = hits.map((h) => h.match).join(' ');
      final unblacklistedCun = cunMatches.where((c) => c.isNotEmpty && !blMatchedText.contains(c)).toList();
      if (unblacklistedCun.length >= 2) {
        structuralWarnings.add('微距量词偏多（${unblacklistedCun.take(4).join('、')}）：建议改为自然直白的空间/动作描写');
        antiStiffPenalty += 2;
      }

      final isIsRepeatReg = RegExp(r'(?<![不还只就也总可若要真倒凡却仍但])是[^。！？，；：\n]{1,12}是');
      final isIsHits = isIsRepeatReg.allMatches(narrJoined).length;
      if (isIsHits >= 2) {
        structuralWarnings.add('“是……是”重复句式偏密（共 $isIsHits 处）：建议拆分为具体动作或陈述');
        antiStiffPenalty += 2;
      }

      if (nonEmptyLines.length >= 2 && RegExp(r'[，、；：]$').hasMatch(nonEmptyLines.last.$2)) {
        structuralWarnings.add('章尾疑似断句/未收束（末行以逗号/顿号/分号/冒号结尾）');
        antiStiffPenalty += 2;
      }
    }

    final penalty = hits.length * 4 +
        longParaCount * longParaPenalty +
        endingWarnCount * 15 +
        consecutiveRuns * 6 +
        ((sentLens.length >= 8 && sentStd < 4.5) ? 5 : 0) +
        quantPenalty +
        antiStiffPenalty;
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
    {'key': 'dialogue', 'label': '群像对话 / 交锋', 'short': '对话', 'desc': '语气节奏区分、潜台词比例、自然呼吸感、去“XXX道”'},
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

  static (String globalBlock, String sceneBlock) splitStyleForScene(
    String raw, {
    String styleScene = 'auto',
    String hintText = '',
  }) {
    if (raw.trim().isEmpty) return ('', '');
    final scenes = parseStyleFingerprint(raw);
    final globalText = (scenes['global'] ?? '').trim();
    final globalBlock = globalText.isNotEmpty
        ? '【全局基础文风与个人禁忌（必须严格执行）】\n${_clip(globalText, 1200)}'
        : '';
    final target = styleScene == 'auto' ? _inferStyleScene(hintText) : styleScene;
    String sceneBlock = '';
    if (target != 'global' && (scenes[target] ?? '').trim().isNotEmpty) {
      final label = styleSceneMeta.firstWhere((m) => m['key'] == target, orElse: () => {'label': target})['label']!;
      sceneBlock = '【当前场景专属文风约束：$label（优先严格贴合）】\n${_clip(scenes[target]!.trim(), 1000)}';
    }
    return (globalBlock, sceneBlock);
  }

  static String resolveStyleForScene(String raw, {String styleScene = 'auto', String hintText = ''}) {
    final (g, s) = splitStyleForScene(raw, styleScene: styleScene, hintText: hintText);
    return [if (g.isNotEmpty) g, if (s.isNotEmpty) s].join('\n\n');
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

  /// Split Markdown asset into (staticAnchorPart, dynamicRecalledPart) with strict heading deduplication.
  /// `staticAnchorPart` depends ONLY on `md` & `alwaysIncludeHints`, staying byte-identical for Prompt Prefix Caching.
  static (String staticPart, String dynamicPart) splitMarkdownStaticAndDynamic(
    String md,
    String queryBlob, {
    int staticMaxChars = 1600,
    int dynamicMaxChars = 1000,
    List<String> alwaysIncludeHints = const [],
  }) {
    final text = md.trim();
    if (text.isEmpty) return ('', '');
    if (text.length <= staticMaxChars) return (text, '');
    final headingReg = RegExp(r'^(#{1,4}\s+.+)$', multiLine: true);
    final matches = headingReg.allMatches(text).toList();
    if (matches.isEmpty) return (_clip(text, staticMaxChars), '');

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
    if (sections.length <= 1) return (_clip(text, staticMaxChars), '');

    final staticChosen = <({int idx, String body})>[];
    final staticIndices = <int>{};
    final staticHeadings = <String>{};
    int usedStatic = 0;
    for (int i = 0; i < sections.length; i++) {
      final h = sections[i].key;
      final b = sections[i].value;
      if (!(i == 0 || alwaysIncludeHints.any((hint) => h.contains(hint)))) continue;
      final remain = staticMaxChars - usedStatic;
      if (remain < 80) break;
      final piece = b.length <= remain ? b : b.substring(0, remain);
      if (piece.trim().isEmpty) continue;
      staticChosen.add((idx: i, body: piece));
      staticIndices.add(i);
      if (h.isNotEmpty) staticHeadings.add(h);
      usedStatic += piece.length + 2;
      if (staticMaxChars - usedStatic < 40) break;
    }
    final staticPart = staticChosen.map((e) => e.body).join('\n\n');
    if (dynamicMaxChars <= 0 || queryBlob.trim().isEmpty) return (staticPart, '');

    const stopWords = <String>{
      '我们', '你们', '他们', '自己', '这个', '那个', '什么', '怎么', '一个', '已经',
      '开始', '之后', '之前', '然后', '但是', '因为', '所以', '如果', '只是', '没有',
      '不是', '就是', '这里', '那里', '本章', '章节', '剧情', '核心', '目标', '推进',
      '主角', '镜头', '需要', '可以', '准备', '今夜', '孤身',
    };
    final kwFreq = <String, int>{};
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
    if (topKeywords.isEmpty) return (staticPart, '');

    final scored = <({double score, int idx, String body})>[];
    for (int i = 0; i < sections.length; i++) {
      final h = sections[i].key;
      final b = sections[i].value;
      if (staticIndices.contains(i) || (h.isNotEmpty && staticHeadings.contains(h))) continue;
      double sc = 0;
      for (final kw in topKeywords) {
        final lenWeight = kw.length >= 3 ? 1.3 : 1.0;
        if (h.contains(kw)) {
          sc += 7.5 * lenWeight;
        } else if (b.contains(kw)) {
          sc += 1.5 * lenWeight;
        }
      }
      if (sc <= 0) continue;
      scored.add((score: sc, idx: i, body: b));
    }
    if (scored.isEmpty) return (staticPart, '');
    scored.sort((a, b) => b.score != a.score ? b.score.compareTo(a.score) : a.idx.compareTo(b.idx));

    final dynChosen = <({int idx, String body})>[];
    int usedDyn = 0;
    for (final item in scored) {
      final remain = dynamicMaxChars - usedDyn;
      if (remain < 80) break;
      final piece = item.body.length <= remain ? item.body : item.body.substring(0, remain);
      if (piece.trim().isEmpty) continue;
      dynChosen.add((idx: item.idx, body: piece));
      usedDyn += piece.length + 2;
      if (dynamicMaxChars - usedDyn < 40) break;
    }
    dynChosen.sort((a, b) => a.idx.compareTo(b.idx));
    return (staticPart, dynChosen.map((e) => e.body).join('\n\n'));
  }

  /// Block-aligned sliding tail window that keeps the leading prefix byte-identical across incremental appends.
  static String sliceBlockAlignedTail(
    String text, {
    int minKeep = 1200,
    int maxKeep = 2000,
  }) {
    if (text.isEmpty) return '';
    final effMax = max(200, maxKeep);
    final effMin = effMax > 200 ? max(100, min(minKeep, effMax - 100)) : max(50, effMax ~/ 2);
    final step = max(100, effMax - effMin);
    final n = text.length;
    if (n <= effMax) return text;
    final baseStart = ((n - effMin) ~/ step) * step;
    var start = baseStart;
    final searchEnd = min(n, baseStart + 48);
    final nl = text.indexOf('\n', baseStart);
    if (nl != -1 && nl < searchEnd && (nl + 1) < n && (n - (nl + 1)) >= (effMin * 0.8).floor()) {
      start = nl + 1;
    }
    return text.substring(start);
  }

  static List<(String, String)> _positiveCraftExamples = [];

  static Map<String, dynamic> computeChapterPacingBudget(int targetWords, {String outlineText = ''}) {
    final tw = max(400, targetWords);
    final txt = outlineText.trim();
    final pat = RegExp(r'(?:^|\n)\s*(?:\d+[.、)）]|[-*•]?\s*——?\s*场次\s*\d+|第\s*[一二三四五六七八九十\d]+\s*[拍幕场])');
    final beatHits = pat.allMatches(txt).length;
    final beatCount = beatHits > 0 ? min(8, max(1, beatHits)) : 3;
    final wordsPerBeat = max(1, (tw / beatCount).round());
    String mode;
    String guidance;
    String splitWarning = '';
    if (tw < 2000 || wordsPerBeat < 600) {
      mode = '偏紧模式';
      if (beatCount >= 4 && wordsPerBeat < 550) {
        splitWarning = '拆章建议：本章章纲约含 $beatCount 个核心节点但目标仅 $tw 字（平均 $wordsPerBeat 字/节点），建议拆分为两章以免压缩因果或写穿帮。';
      }
      final baseG = _pacingBudgetModes['tight'] ?? '优先压缩低风险过场与背景交代，保留事件发生到矛盾指向主角的因果桥与核心冲突。';
      guidance = '$baseG${splitWarning.isNotEmpty ? splitWarning : '不强塞次要支线。'}';
    } else if (tw > 3200 || wordsPerBeat > 1100) {
      mode = '偏宽模式';
      guidance = _pacingBudgetModes['expanded'] ?? '可将多出的字数用于深化关键冲突、利益博弈、人物潜台词与伏笔铺垫；严禁靠重复精确数字、堆砌无用微动作或客套寒暄注水。';
    } else {
      mode = '均衡模式';
      guidance = _pacingBudgetModes['balanced'] ?? '按标准 2,000~3,000 字/章（2~3 个核心节拍）推进：过场利索带过，核心冲突与转折展开写透。';
    }
    final block = '【本章字数与节奏预算】模式：$mode｜目标约 $tw 字｜识别核心节点约 $beatCount 个（约 $wordsPerBeat 字/节点）\n- 节奏策略：$guidance';
    return {'mode': mode, 'target_words': tw, 'beat_count': beatCount, 'words_per_beat': wordsPerBeat, 'split_chapter_warning': splitWarning, 'prompt_block': block};
  }

  static Map<String, String> resolveGenreTrack(String genre) {
    final g = genre.trim().toLowerCase();
    for (final key in _genreTrackOrder) {
      final spec = _genreTracks[key];
      if (spec == null) continue;
      final kws = (spec['keywords'] as List?)?.map((e) => e.toString().toLowerCase()).toList() ?? const <String>[];
      if (kws.any((kw) => kw.isNotEmpty && g.contains(kw))) {
        return {
          'key': key,
          'label': (spec['label'] ?? '').toString(),
          'craft_rule': (spec['craft_rule'] ?? '').toString(),
          'outline_hint': (spec['outline_hint'] ?? '').toString(),
        };
      }
    }
    final fallback = _genreTracks['upgrade_thrill']!;
    return {
      'key': 'upgrade_thrill',
      'label': (fallback['label'] ?? '升级爽文').toString(),
      'craft_rule': (fallback['craft_rule'] ?? '').toString(),
      'outline_hint': (fallback['outline_hint'] ?? '').toString(),
    };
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
    String prevSummaries = '',
    String prevChapterTail = '',
    List<String> avoidPhrases = const [],
    int exampleSeed = 0,
  }) {
    final styleGuide = switch (platformStyle) {
      PlatformStyle.qidianClassic => '【平台流派：起点经典剧情】世界观扎实、人物有理有据、伏笔草蛇灰线，避免无脑降智。',
      PlatformStyle.fanqieFast => '【平台流派：番茄快节奏短句】单段不超3行，对话与动作高频推进，每千字一个小冲突，章末强悬念钩子。',
      PlatformStyle.feiluCool => '【平台流派：飞卢极致爽点】开篇直奔爽点与反差反馈，节奏极快，零拖泥带水。',
      PlatformStyle.urbanBrainhole => '【平台流派：都市脑洞反套路】切口清奇、日常反差情绪拉满，对话接地气有梗。',
      PlatformStyle.fanficImmersion => '【平台流派：同人原著沉浸】严格贴合原著时间线、战力与角色性格，绝不 OOC。',
    };
    final track = resolveGenreTrack(project?.genre ?? '');
    final trackKeyForPara = (track['key'] ?? '').toString();
    final fastMobile = platformStyle == PlatformStyle.fanqieFast ||
        platformStyle == PlatformStyle.feiluCool ||
        platformStyle == PlatformStyle.urbanBrainhole ||
        trackKeyForPara == 'brainhole_farming' ||
        trackKeyForPara == 'urban_brainhole';
    final maxParaChars = fastMobile ? 65 : 100;
    final avgPara = fastMobile ? 32 : 56;
    final estParas = max(4, (max(180, targetWords) / avgPara).round());
    final paraMin = max(4, (estParas * 0.82).floor());
    final paraMax = max(paraMin + 3, (estParas * 1.22).ceil());
    final basePair = _positiveCraftExamples.isNotEmpty ? _positiveCraftExamples.first : null;
    final altIdx = _positiveCraftExamples.isNotEmpty ? exampleSeed.abs() % _positiveCraftExamples.length : 0;
    final altPair = (altIdx != 0 && _positiveCraftExamples.length > altIdx) ? _positiveCraftExamples[altIdx] : null;

    final isBeatMode = mode == 'beat_sheet';
    final trackKey = (track['key'] ?? 'upgrade_thrill').toString();
    final trackExamples = getTrackCraftExamples(trackKey);
    final chapterType = detectChapterType(
      chapterOutline: chapterOutline,
      extraInstruction: instruction,
      genre: project?.genre ?? '',
    );
    final pacing = _chapterPacingProfiles[chapterType] ?? _chapterPacingProfiles['冲突交锋']!;
    final prepW = (targetWords * pacing.$1).round();
    final climaxW = (targetWords * pacing.$2).round();
    final hookW = max(150, targetWords - prepW - climaxW);
    final pacingLabel = pacing.$4
        .replaceAll('{p}', '$prepW')
        .replaceAll('{c}', '$climaxW')
        .replaceAll('{h}', '$hookW');

    // Pure static system prompt (zero targetWords / mode numbers) so switching modes or word count
    // preserves 100% KV Prefix Cache across continuations and re-rolls.
    final sysSb = StringBuffer();
    if (isBeatMode) {
      final upAnchor = (_upstreamPlanningRules['chapter_word_anchor'] ?? '默认锚定 2,000~3,000 字/章、每章 2~3 个核心场景/节拍。').toString();
      final upDialogue = (_upstreamPlanningRules['no_slogan_dialogue'] ?? '只写人物态度转折与信息意图，禁硬预设口号短台词与口头禅。').toString();
      final upTells = (_upstreamPlanningRules['causal_tell_markers'] ?? '').toString();
      sysSb
        ..writeln('你是职业网文两段式工业化编剧。严禁撰写连贯小说正文！')
        ..writeln('请仅输出紧扣故事推进、详略得当的结构化章节细纲/节拍骨架（$upAnchor），$upDialogue$upTells开局直入冲突，不要寒暄。');
    } else {
      final pnPace = (_proseNaturalnessRules['pacing_vs_human_breath'] ?? '无关紧要的过场、背景利索带过，关键冲突与转折写透。').toString();
      final pnNum = (_proseNaturalnessRules['number_precision'] ?? '精确数字仅留给当前关键资源/账目，无关背景用自然模糊表达。').toString();
      final pnBridge = (_proseNaturalnessRules['causal_bridge'] ?? '禁剪掉“事件发生→矛盾指向主角”的过渡句。').toString();
      final pnPov = (_proseNaturalnessRules['pov_anchoring'] ?? '开场与转场绑定当前视角人物现场动作与感官，禁俯拍路人再硬切主角。').toString();
      final pnTime = (_proseNaturalnessRules['timeline_and_common_sense'] ?? '感官/道具/台词符合当下时间点。').toString();
      final pnDlg = (_proseNaturalnessRules['natural_dialogue'] ?? '多数台词干净直说，绝不要每句硬加语气助词（一般人物禁强加固定口头禅或小动作）。').toString();
      sysSb
        ..writeln('你是职业网文白金作家，严格按以下规则直接输出小说正文（禁输出标题、前言或任何解释）：')
        ..writeln('1. 故事推进与六项写作底线：①详略分寸：$pnPace②精确数字克制：$pnNum③因果桥不断层：$pnBridge④视角锚点连贯：$pnPov⑤常识与时间线自洽：$pnTime⑥严禁凑字微动作：禁堆砌“半寸/两寸/反复摆弄物件”等拖节奏细节。')
        ..writeln('2. 自然去套壳（关键处利落落笔，禁心理播报与万能比喻）：');
      if (basePair != null) {
        sysSb
          ..writeln('   - ${basePair.$1}')
          ..writeln('   - ${basePair.$2}');
      }
      sysSb.writeln('3. 节奏与收尾：遵循用户消息中的单段字数上限；$pnDlg章尾卡在转折/台词/悬念，禁总结升华。');
    }

    final queryBlob = '$chapterOutline\n${draftText.length > 800 ? draftText.substring(draftText.length - 800) : draftText}\n$instruction';
    String globalStyleBlk = '';
    String sceneStyleBlk = '';
    String wbStatic = '';
    String wbDynamic = '';
    String cmStatic = '';
    String cmDynamic = '';
    if (project != null) {
      if (includeStyleFingerprint && project.styleFingerprint.isNotEmpty) {
        final (g, s) = splitStyleForScene(
          project.styleFingerprint,
          styleScene: styleScene,
          hintText: '$chapterOutline\n$instruction',
        );
        globalStyleBlk = g;
        sceneStyleBlk = s;
      }
      if (includeWorldBible && project.worldBible.isNotEmpty) {
        final (st, dy) = splitMarkdownStaticAndDynamic(
          project.worldBible,
          queryBlob,
          staticMaxChars: 1600,
          dynamicMaxChars: 1000,
          alwaysIncludeHints: const ['核心梗', '金手指', '力量体系', '刻度尺', '毒点避坑', '避坑红线'],
        );
        wbStatic = st;
        wbDynamic = dy;
      }
      if (includeCharacters && project.characterMatrix.isNotEmpty) {
        final (st, dy) = splitMarkdownStaticAndDynamic(
          project.characterMatrix,
          queryBlob,
          staticMaxChars: 1400,
          dynamicMaxChars: 1000,
          alwaysIncludeHints: const ['主角', '核心角色', '男主'],
        );
        cmStatic = st;
        cmDynamic = dy;
      }
    }

    // === 1. STATIC PREFIX (project/chapter-invariant: byte-identical across continuations & re-rolls) ===
    final userSb = StringBuffer();
    userSb.writeln('【平台与题材硬规则】赛道：${track['label']}｜$styleGuide\n${track['craft_rule']!}\n单段不超过 $maxParaChars 字，${fastMobile ? '以 1~3 句短段为主（约 20~35 字/段），场景切换/转场时用 1~2 句连贯动作或感官衔接，忌连排 3 段以上单分句碎行' : '短中长错落（约 38~60 字/段），大场面适度中段蓄势、交锋切短段，忌机械碎句断行'}。');
    if (track['key'] == 'brainhole_farming') {
      userSb.writeln('【脑洞词条显性呈现】若本拍涉及词条觉醒、演化变异或收益结算，必须单独起行给出简短【词条名：效果/代价】提示块（1~3行以内），忌只用比喻带过、忌堆砌冗长小数属性表。');
    }
    if (!isBeatMode && trackExamples.isNotEmpty) {
      userSb.writeln('【本赛道文风对标范例（学神韵与人味，禁抄剧情）】\n${trackExamples.map((e) => '- $e').join('\n')}');
    }
    if (!isBeatMode && altPair != null) {
      userSb.writeln('【本项目补充去套壳范例】\n- ${altPair.$1}\n- ${altPair.$2}');
    }
    if (!isBeatMode) {
      final pnAntiStiff = (_proseNaturalnessRules['anti_stiff_prose'] ?? '描写与修辞克制：比喻同句只留最贴切的一个（禁“像……像……”连打）；删去无具体画面的抽象叠词与过细量词；减少固定关联词复读；非系统面板禁罗列参数清单；同级铺垫一略一详合并。').toString();
      final pnDlgGround = (_proseNaturalnessRules['dialogue_grounding'] ?? '对话防剧本念白：面对面问答忌连续多段一句一段光秃秃念台词，适时穿插动作神态或场景细节，合并“嗯/啊/是吗/然后呢”水词（短信/弹幕/口号/念信除外）。').toString();
      final pnFmt = (_proseNaturalnessRules['formatting_hygiene'] ?? '排版与标点底线：慎用破折号“——”；对话加双引号且换人必另起段；全用中文全角标点不夹空格不用特殊装饰符号；忌碎段、文字墙与半句乱分行。').toString();
      userSb.writeln('【去文风呆板与排版底线】\n- $pnAntiStiff\n- $pnDlgGround\n- $pnFmt');
    }
    if (project != null) {
      userSb.writeln('【当前作品】《${project.title}》（${project.genre}）');
      if (project.logline.isNotEmpty) userSb.writeln('核心梗：${_clip(project.logline, 400)}');
      if (globalStyleBlk.isNotEmpty) userSb.writeln('\n$globalStyleBlk');
      if (wbStatic.isNotEmpty) userSb.writeln('\n【世界观核心设定（严禁违背）】\n$wbStatic');
      if (cmStatic.isNotEmpty) userSb.writeln('\n【核心人物卡与语气定位（严禁 OOC）】\n$cmStatic');
      if (volumeMemories.isNotEmpty) {
        final recentVms = volumeMemories.length > 4
            ? volumeMemories.sublist(volumeMemories.length - 4)
            : volumeMemories;
        userSb.writeln('\n【L2 卷级滚动总记忆与未回收伏笔】');
        for (final vm in recentVms) {
          final fs = vm.openForeshadows.trim().isNotEmpty ? ' | 未回收伏笔：${vm.openForeshadows.trim()}' : '';
          userSb.writeln('- 第${vm.chapterStart}–${vm.chapterEnd}章：${vm.summary}$fs');
        }
      }
    }

    if (prevSummaries.trim().isNotEmpty || prevChapterTail.trim().isNotEmpty) {
      userSb.writeln('\n【L1 近期剧情记忆与上章结尾衔接（严禁吃书或断档）】');
      if (prevSummaries.trim().isNotEmpty) {
        userSb.writeln(_clip(prevSummaries.trim(), 900));
      }
      if (prevChapterTail.trim().isNotEmpty) {
        final tail = prevChapterTail.trim();
        final sliced = tail.length > 800 ? tail.substring(tail.length - 800) : tail;
        userSb.writeln('上一章结尾：\n$sliced');
      }
    }

    if (referenceChunks.isNotEmpty) {
      userSb.writeln('\n【参考片段（仅学习节奏、动作质感与情绪结构，严禁照抄人名/剧情）】');
      for (int i = 0; i < min(3, referenceChunks.length); i++) {
        final c = referenceChunks[i];
        userSb.writeln('参考${i + 1}（《${c.bookTitle}》${c.chapterTitle}）：${_clip(c.content, 720)}');
      }
    }

    // === 2. DYNAMIC SUFFIX (recalled sections, scene style, outline, block-aligned draft & task) ===
    if (wbDynamic.isNotEmpty) {
      userSb.writeln('\n【世界观按需关联设定（与当前场景相关）】\n$wbDynamic');
    }
    if (cmDynamic.isNotEmpty) {
      userSb.writeln('\n【关联出场人物卡】\n$cmDynamic');
    }
    if (sceneStyleBlk.isNotEmpty) {
      userSb.writeln('\n$sceneStyleBlk');
    }
    if (chapterOutline.trim().isNotEmpty) {
      userSb.writeln('\n【本章细纲】\n${_clip(chapterOutline.trim(), 2200)}');
    }
    if (draftText.trim().isNotEmpty) {
      final tail = sliceBlockAlignedTail(draftText, minKeep: 1200, maxKeep: 2000);
      userSb.writeln('\n【已有正文末尾（紧接此处续写，禁复述已写句）】\n$tail');
    }
    if (instruction.trim().isNotEmpty) {
      userSb.writeln('\n【作者指令】\n${instruction.trim()}');
    }
    if (avoidPhrases.isNotEmpty) {
      final cleanAvoid = avoidPhrases.map((e) => e.trim()).where((e) => e.isNotEmpty).take(8).toList();
      if (cleanAvoid.isNotEmpty) {
        userSb.writeln('\n【跨章/本章高频复读动作词（本段请换新写法，避免疲劳）】：${cleanAvoid.join('、')}');
      }
    }
    if (!isBeatMode) {
      userSb.writeln(
        '\n【落笔前 3 项底线（最高优先级 | 模式：$mode）】\n'
        '① 故事推进与详略得当（章型：$chapterType）：快速入题不水铺垫，目标约 $targetWords 字（建议 $paraMin~$paraMax 个短段；$pacingLabel）；\n'
        '② 六项底线：无关过场利索带过、关键冲突写透；因果桥不断层、开场锚定当前视角人物（禁俯拍路人再硬切）；感官/道具/台词符合当下时间线（蓄谋设局用反常破绽明示信息差）；非关键背景禁滥用精确数字；禁水微动作；多数台词干净直说，绝不要每句硬加语气助词，既禁电报碎句硬切也禁注水；\n'
        '③ 结尾卡在实质剧情转折、关键台词或悬念画面，禁止总结升华句。',
      );
    } else {
      userSb.writeln(
        '\n【节拍骨架输出校验（最高优先级 | 对应约 $targetWords 字正文体量）】\n'
        '① 仅输出结构化 Markdown 节拍细纲（推荐 4~6 拍：1.入场困境/信息差 -> 2.试探与拉扯 -> 3.先抑后扬转折 -> 4.高潮爆发 -> 5.章末硬钩子）；\n'
        '② 每拍标明 POV角色、关键动作锚点、信息差变化与目标字数；\n'
        '③ 严禁直接写成连续小说正文！',
      );
    }

    final fallbackPrompt = isBeatMode
        ? '请结合当前世界观、人物设定与前文剧情，为本章设计 4~6 个强冲突推进节拍骨架与章末钩子（不要写正文）。'
        : '请继续撰写下一段正文。';

    return [
      {'role': 'system', 'content': sysSb.toString()},
      {'role': 'user', 'content': userSb.toString().trim().isEmpty ? fallbackPrompt : userSb.toString()},
    ];
  }

  static List<String> extractOverusedPhrasesLocal(
    String text, {
    int minCount = 3,
    int maxItems = 8,
    List<String> ignoreTerms = const [],
  }) {
    if (text.length < 120) return const [];
    final stopPhrases = _overusedStopPhrases;
    final cleanIgnore = ignoreTerms
        .map((e) => e.trim())
        .where((e) => e.length >= 2)
        .toSet();
    final compactLen = countCleanChars(text);
    final dynMin = compactLen >= 1600
        ? max(minCount, (compactLen / 550).round())
        : minCount;
    final counts = <String, int>{};
    for (final m in RegExp(r'[\u4e00-\u9fff]{3,}').allMatches(text)) {
      final run = m.group(0)!;
      final rlen = run.length;
      for (final n in const [3, 4]) {
        if (rlen < n) continue;
        for (int i = 0; i <= rlen - n; i++) {
          final seg = run.substring(i, i + n);
          if (stopPhrases.contains(seg)) continue;
          if (_boundaryFuncChars.contains(seg[0]) ||
              _boundaryFuncChars.contains(seg[seg.length - 1])) {
            continue;
          }
          if (cleanIgnore.any((term) => term == seg || term.contains(seg) || seg.contains(term))) {
            continue;
          }
          counts[seg] = (counts[seg] ?? 0) + 1;
        }
      }
    }
    final ranked = counts.entries.where((e) => e.value >= dynMin).toList()
      ..sort((a, b) {
        final cmpCnt = b.value.compareTo(a.value);
        if (cmpCnt != 0) return cmpCnt;
        final cmpLen = b.key.length.compareTo(a.key.length);
        if (cmpLen != 0) return cmpLen;
        return a.key.compareTo(b.key);
      });
    bool overlapsWindow(String a, String b, {int minK = 2}) {
      if (a.contains(b) || b.contains(a)) return true;
      final maxK = min(a.length, b.length) - 1;
      for (int k = maxK; k >= minK; k--) {
        if (a.endsWith(b.substring(0, k)) || b.endsWith(a.substring(0, k))) {
          return true;
        }
      }
      return false;
    }
    final chosen = <String>[];
    final suppressed = <String>[];
    for (final entry in ranked) {
      final phrase = entry.key;
      if (chosen.any((c) => overlapsWindow(phrase, c)) ||
          suppressed.any((s) => overlapsWindow(phrase, s))) {
        suppressed.add(phrase);
        continue;
      }
      chosen.add(phrase);
      if (chosen.length >= maxItems) break;
    }
    return chosen;
  }

  static const Set<String> auditRepairTargetCats = {'物态伤势', '时间动线', '价格账本', '战力', '信息差', '人设', '去AI'};

  static List<Map<String, dynamic>> filterAuditRepairIssues(
    List<Map<String, dynamic>> consistencyIssues, {
    int maxItems = 6,
  }) {
    return consistencyIssues.where((it) {
      final sev = (it['severity'] ?? 'low').toString().toLowerCase();
      final cat = (it['category'] ?? '').toString().trim();
      final issue = (it['issue'] ?? '').toString().trim();
      if (issue.isEmpty) return false;
      return sev == 'high' || sev == 'medium' || cat.isEmpty || auditRepairTargetCats.contains(cat);
    }).take(maxItems).toList();
  }

  static List<Map<String, String>> buildAuditRepairMessages({
    required String content,
    required List<Map<String, dynamic>> consistencyIssues,
    String genre = '',
  }) {
    final selected = filterAuditRepairIssues(consistencyIssues, maxItems: 6);
    final track = genre.trim().isNotEmpty ? resolveGenreTrack(genre) : {'label': '通用网文'};
    final lines = <String>[];
    for (int i = 0; i < selected.length; i++) {
      final it = selected[i];
      final ev = (it['evidence'] ?? '').toString().trim();
      final sg = (it['suggestion'] ?? '').toString().trim();
      lines.add('${i + 1}. [${it['severity'] ?? 'low'}/${it['category'] ?? '综合'}] ${it['issue'] ?? ''}${ev.isNotEmpty ? '｜原文证据：$ev' : ''}${sg.isNotEmpty ? '｜建议：$sg' : ''}');
    }
    final sys = '你是男频长篇小说精修责编。请仅针对给出的【闭环审计冲突项】输出最小范围的逐字外科修补补丁，严格返回合法 JSON：{"patches":[{"issue_type":"logic|craft","category":"物态伤势|时间动线|价格账本|战力|信息差|人设|去AI","original_excerpt":"精确原句(15~180字)","revised_excerpt":"最小替换文本","reason":"修复点"}]}。铁律：1.original_excerpt必须逐字出现在原文；2.仅修【待修闭环审计问题】明确列出的逻辑/物态/账本/动线/战力/信息差冲突或指定去AI套话（去AI填 issue_type=craft, category=去AI），严禁自行新增未列出的问题或触碰无关段落；3.严禁抹平原有文风、幽默吐槽、群像拌嘴与呼吸感。';
    return [
      {'role': 'system', 'content': sys},
      {'role': 'user', 'content': '题材赛道：${track['label']}\n\n【待修闭环审计问题】\n${lines.join('\n')}\n\n【原章节正文】\n$content'},
    ];
  }

  static Map<String, dynamic> applyNonOverlappingSurgicalPatches(String content, List<dynamic> patches) {
    final spans = <Map<String, dynamic>>[];
    final details = <Map<String, dynamic>>[];
    for (int i = 0; i < patches.length; i++) {
      final raw = patches[i];
      if (raw is! Map) continue;
      final orig = (raw['original_excerpt'] ?? '').toString();
      final rev = (raw['revised_excerpt'] ?? '').toString();
      final reason = (raw['reason'] ?? '').toString();
      final issueType = (raw['issue_type'] ?? 'logic').toString();
      final cat = (raw['category'] ?? '').toString();
      if (orig.trim().isEmpty) {
        details.add({'id': i + 1, 'issue_type': issueType, 'category': cat, 'original_excerpt': orig, 'revised_excerpt': rev, 'reason': reason, 'match_tier': 'miss', 'applied': false});
        continue;
      }
      int start = content.indexOf(orig);
      int end = start >= 0 ? start + orig.length : -1;
      String tier = 'exact';
      if (start < 0) {
        final tokens = orig.trim().split(RegExp(r'\s+')).where((t) => t.isNotEmpty).map(RegExp.escape).join(r'\s*');
        if (tokens.isNotEmpty) {
          final m = RegExp(tokens).firstMatch(content);
          if (m != null) {
            start = m.start;
            end = m.end;
            tier = 'normalized';
          }
        }
      }
      if (start < 0 || end <= start) {
        details.add({'id': i + 1, 'issue_type': issueType, 'category': cat, 'original_excerpt': orig, 'revised_excerpt': rev, 'reason': reason, 'match_tier': 'miss', 'applied': false});
        continue;
      }
      final overlaps = spans.any((s) => !(end <= (s['start'] as int) || start >= (s['end'] as int)));
      if (overlaps) {
        details.add({'id': i + 1, 'issue_type': issueType, 'category': cat, 'original_excerpt': orig, 'revised_excerpt': rev, 'reason': reason, 'match_tier': 'overlap', 'applied': false});
        continue;
      }
      final entry = {'id': i + 1, 'issue_type': issueType, 'category': cat, 'original_excerpt': content.substring(start, end), 'revised_excerpt': rev, 'reason': reason, 'match_tier': tier, 'applied': true};
      spans.add({'start': start, 'end': end, 'rev': rev});
      details.add(entry);
    }
    spans.sort((a, b) => (b['start'] as int).compareTo(a['start'] as int));
    String patched = content;
    int replacedLen = 0;
    for (final sp in spans) {
      final st = sp['start'] as int;
      final en = sp['end'] as int;
      replacedLen += (en - st);
      patched = patched.replaceRange(st, en, sp['rev'] as String);
    }
    final applied = details.where((d) => d['applied'] == true).toList();
    final pres = content.isEmpty ? 1.0 : ((content.length - replacedLen).clamp(0, content.length) / content.length);
    return {
      'patched_content': patched,
      'patch_details': details,
      'applied_patches': applied,
      'skipped_count': patches.length - applied.length,
      'preservation_ratio': double.parse(pres.toStringAsFixed(4)),
    };
  }


  /// Losslessly split unbroken paragraphs longer than [maxParaChars] on natural
  /// sentence-ending punctuation / closing quotes without mutating any character.
  static String breakLongParagraphs(String text, {int maxParaChars = 220, int targetChunkChars = 120}) {
    if (text.isEmpty || text.length <= maxParaChars) return text;
    const endPunct = {'。', '！', '？'};
    const openQuotes = {'“', '「', '『'};
    const closeQuotes = {'”', '」', '』'};
    const closeChars = {'”', '’', '」', '』', '》', '）', ')'};
    final lines = text.split('\n');
    final outLines = <String>[];
    var changed = false;
    for (final line in lines) {
      if (line.trim().length <= maxParaChars) {
        outLines.add(line);
        continue;
      }
      final n = line.length;
      var quoteDepth = 0;
      final breaks = <int>[];
      final fallbackBreaks = <int>[];
      var i = 0;
      while (i < n) {
        final ch = line[i];
        if (openQuotes.contains(ch)) {
          quoteDepth++;
        } else if (closeQuotes.contains(ch) && quoteDepth > 0) {
          quoteDepth--;
        }
        if (endPunct.contains(ch)) {
          var j = i + 1;
          while (j < n && closeChars.contains(line[j])) {
            if (closeQuotes.contains(line[j]) && quoteDepth > 0) quoteDepth--;
            j++;
          }
          if (j < n) {
            if (quoteDepth == 0) breaks.add(j);
            fallbackBreaks.add(j);
          }
          i = j;
          continue;
        }
        i++;
      }
      final pts = breaks.isNotEmpty ? breaks : fallbackBreaks;
      if (pts.isEmpty) {
        outLines.add(line);
        continue;
      }
      final chunks = <String>[];
      var start = 0;
      for (final pt in pts) {
        if (pt - start >= targetChunkChars && n - pt >= 25) {
          chunks.add(line.substring(start, pt));
          start = pt;
        }
      }
      if (start < n) chunks.add(line.substring(start));
      if (chunks.length <= 1) {
        outLines.add(line);
      } else {
        changed = true;
        outLines.addAll(chunks);
      }
    }
    return changed ? outLines.join('\n') : text;
  }

  static String _clip(String s, int maxLen) => s.length <= maxLen ? s : '${s.substring(0, maxLen)}...';
}

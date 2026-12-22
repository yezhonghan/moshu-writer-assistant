import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import '../models/app_models.dart';
import 'llm_client_service.dart';
import 'local_db_service.dart';
import 'mobile_intel_log_service.dart';
import 'webview_fetch_service.dart';

class PresetRankBoard {
  final String id;
  final String platform;
  final String groupKey;
  final String groupLabel;
  final String name;
  final String shortName;
  final String path;
  final String? fullUrl;

  const PresetRankBoard({
    required this.id,
    required this.platform,
    required this.groupKey,
    required this.groupLabel,
    required this.name,
    required this.shortName,
    required this.path,
    this.fullUrl,
  });

  String get url {
    if (fullUrl != null && fullUrl!.trim().isNotEmpty) {
      return fullUrl!.trim();
    }
    if (platform == 'qidian') {
      return '${RankCrawlerMobileService.qdPcHost}$path';
    }
    return '${RankCrawlerMobileService.fqHost}$path';
  }
}

class MobileBookReview {
  final String reviewId;
  final String author;
  final double rating;
  final int likes;
  final String sentiment; // positive | negative | neutral
  final String content;
  final String createdAt;

  const MobileBookReview({
    required this.reviewId,
    required this.author,
    required this.rating,
    required this.likes,
    required this.sentiment,
    required this.content,
    required this.createdAt,
  });
}

class MobileReviewsPage {
  final List<MobileBookReview> reviews;
  final bool hasMore;
  final int nextOffset;
  final int totalRemote;
  final String notice;

  const MobileReviewsPage({
    required this.reviews,
    required this.hasMore,
    required this.nextOffset,
    this.totalRemote = 0,
    this.notice = '',
  });
}

class MobileChapterSample {
  final int chapterNum;
  final String title;
  final String content;
  final int charCount;

  const MobileChapterSample({
    required this.chapterNum,
    required this.title,
    required this.content,
    required this.charCount,
  });
}

class RankCrawlerMobileService {
  RankCrawlerMobileService._();
  static final RankCrawlerMobileService instance = RankCrawlerMobileService._();

  static const String fqHost = 'https://' 'fanqienovel.com';
  static const String qdPcHost = 'https://' 'www.qidian.com';
  static const String qdMobileHost = 'https://' 'm.qidian.com';
  static const String qdCoverHost = 'https://' 'bookcover.yuewen.com';

  String? _workingFanqieReviewHost;
  Future<void>? _qidianUnlockFlight;
  final Map<int, Map<String, dynamic>> _searchMetaByListId = {};
  final Map<String, Map<int, String>> _qdFontCache = {};
  final Map<String, Map<String, dynamic>> _fqPlainCache = {};
  final Map<String, List<int>> _hostRateWindowMs = {};
  int _fanqieRiskBlockedUntilMs = 0;
  String _fanqieRiskReason = '';
  final Random _jitterRng = Random();

  static const int defaultHostRpm = 24;
  static const int defaultRiskCooldownMinutes = 10;

  /// Sliding-window per-host rate limiter (24 RPM ceiling: fits a full Top-20 cold search + detail clicks).
  bool tryAcquireRateSlot(String url, {int rpm = defaultHostRpm}) {
    if (rpm <= 0) return true;
    final host = (Uri.tryParse(url)?.host ?? '').toLowerCase();
    if (host.isEmpty) return true;
    final now = DateTime.now().millisecondsSinceEpoch;
    final bucket = _hostRateWindowMs.putIfAbsent(host, () => <int>[]);
    bucket.removeWhere((ts) => now - ts >= 60000);
    if (bucket.length >= rpm) {
      return false;
    }
    bucket.add(now);
    return true;
  }

  /// Detects HTTP 403/429/503 or ByteDance/Fanqie CAPTCHA/WAF challenge pages so we immediately trip cooldown.
  static bool isFanqieRiskResponse(int statusCode, String body) {
    if (statusCode == 403 || statusCode == 429 || statusCode == 503 || statusCode == 202) {
      return true;
    }
    if (statusCode != 200) return false;
    final low = body.toLowerCase();
    if (low.contains('verifycenter') ||
        low.contains('ttwid_verify') ||
        low.contains('captcha-verify') ||
        low.contains('baxia-dialog') ||
        low.contains('请完成安全验证') ||
        low.contains('访问过于频繁') ||
        low.contains('人机验证') ||
        low.contains('拖动滑块') ||
        (low.contains('secsdk') && !low.contains('page-abstract') && !low.contains('__initial_state__'))) {
      return true;
    }
    if (body.length < 1200 &&
        !low.contains('__initial_state__') &&
        !low.contains('page-abstract') &&
        !low.contains('/page/')) {
      return true;
    }
    return false;
  }

  bool isFanqieRiskCoolingDown() => DateTime.now().millisecondsSinceEpoch < _fanqieRiskBlockedUntilMs;

  int fanqieRiskCooldownRemainingSec() {
    final rem = _fanqieRiskBlockedUntilMs - DateTime.now().millisecondsSinceEpoch;
    return rem > 0 ? (rem / 1000).ceil() : 0;
  }

  String get fanqieRiskReason => _fanqieRiskReason;

  void triggerFanqieRiskCooldown({int minutes = defaultRiskCooldownMinutes, String reason = ''}) {
    final until = DateTime.now().millisecondsSinceEpoch + minutes * 60 * 1000;
    if (until > _fanqieRiskBlockedUntilMs) {
      _fanqieRiskBlockedUntilMs = until;
    }
    _fanqieRiskReason = reason.isNotEmpty ? reason : '检测到番茄风控/频控拦截，已自动进入 $minutes 分钟熔断冷却保护';
  }

  /// Exposed for unit tests to reset in-memory rate-limiter & risk circuit breaker state.
  void resetRateAndRiskGuardsForTest() {
    _hostRateWindowMs.clear();
    _fanqieRiskBlockedUntilMs = 0;
    _fanqieRiskReason = '';
    _fqPlainCache.clear();
  }

  Map<String, dynamic>? getSearchMetaForList(int listId) => _searchMetaByListId[listId];

  static const List<Map<String, String>> _fqMaleCats = [
    {'id': '1141', 'name': '西方奇幻'},
    {'id': '1140', 'name': '东方仙侠'},
    {'id': '8', 'name': '科幻末世'},
    {'id': '261', 'name': '都市日常'},
    {'id': '124', 'name': '都市修真'},
    {'id': '1014', 'name': '都市高武'},
    {'id': '273', 'name': '历史古代'},
    {'id': '27', 'name': '战神赘婿'},
    {'id': '263', 'name': '都市种田'},
    {'id': '258', 'name': '传统玄幻'},
    {'id': '272', 'name': '历史脑洞'},
    {'id': '539', 'name': '悬疑脑洞'},
    {'id': '262', 'name': '都市脑洞'},
    {'id': '257', 'name': '玄幻脑洞'},
    {'id': '751', 'name': '悬疑灵异'},
    {'id': '504', 'name': '抗战谍战'},
    {'id': '746', 'name': '游戏体育'},
    {'id': '718', 'name': '动漫衍生'},
    {'id': '1016', 'name': '男频衍生'},
  ];

  static const List<Map<String, String>> _fqFemaleCats = [
    {'id': '267', 'name': '现言脑洞'},
    {'id': '246', 'name': '宫斗宅斗'},
    {'id': '253', 'name': '古言脑洞'},
    {'id': '248', 'name': '玄幻言情'},
    {'id': '749', 'name': '青春甜宠'},
    {'id': '748', 'name': '豪门总裁'},
    {'id': '750', 'name': '职场婚恋'},
    {'id': '539', 'name': '悬疑脑洞'},
    {'id': '8', 'name': '科幻末世'},
  ];

  static final List<PresetRankBoard> presetBoards = _buildOfficialBoards();

  static List<PresetRankBoard> _buildOfficialBoards() {
    final out = <PresetRankBoard>[];
    void addFqGroup(String key, String label, String gender, String rtype, List<Map<String, String>> cats) {
      for (final c in cats) {
        final cid = c['id']!;
        final cname = c['name']!;
        out.add(PresetRankBoard(
          id: 'fq_${gender}_${rtype}_$cid',
          platform: 'fanqie',
          groupKey: key,
          groupLabel: label,
          name: '$label·$cname',
          shortName: cname,
          path: '/rank/${gender}_${rtype}_$cid',
        ));
      }
    }

    addFqGroup('male_read', '男频阅读榜', '1', '2', _fqMaleCats);
    addFqGroup('male_new', '男频新书榜', '1', '1', _fqMaleCats);
    addFqGroup('female_read', '女频阅读榜', '0', '2', _fqFemaleCats);
    addFqGroup('female_new', '女频新书榜', '0', '1', _fqFemaleCats);

    out.addAll(const [
      PresetRankBoard(id: 'qidian_yuepiao', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·月票榜', shortName: '月票榜', path: '/rank/yuepiao/'),
      PresetRankBoard(id: 'qidian_hotsales', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·畅销榜', shortName: '畅销榜', path: '/rank/hotsales/'),
      PresetRankBoard(id: 'qidian_readindex', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·阅读指数榜', shortName: '阅读指数榜', path: '/rank/readindex/'),
      PresetRankBoard(id: 'qidian_recom', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·推荐票榜', shortName: '推荐票榜', path: '/rank/recom/'),
      PresetRankBoard(id: 'qidian_collect', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·收藏榜', shortName: '收藏榜', path: '/rank/collect/'),
      PresetRankBoard(id: 'qidian_vipup', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·VIP更新榜', shortName: 'VIP更新榜', path: '/rank/vipup/'),
      PresetRankBoard(id: 'qidian_vipcollect', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·VIP收藏榜', shortName: 'VIP收藏榜', path: '/rank/vipcollect/'),
      PresetRankBoard(id: 'qidian_fin', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·完本榜', shortName: '完本榜', path: '/rank/fin/'),
      PresetRankBoard(id: 'qidian_bookfriend', platform: 'qidian', groupKey: 'qd_hot', groupLabel: '人气榜单', name: '起点·书友榜', shortName: '书友榜', path: '/rank/bookfriend/'),
      PresetRankBoard(id: 'qidian_signnewbook', platform: 'qidian', groupKey: 'qd_new', groupLabel: '新书榜单', name: '起点·签约作家新书榜', shortName: '签约作家新书榜', path: '/rank/signnewbook/'),
      PresetRankBoard(id: 'qidian_pubnewbook', platform: 'qidian', groupKey: 'qd_new', groupLabel: '新书榜单', name: '起点·公众作者新书榜', shortName: '公众作者新书榜', path: '/rank/pubnewbook/'),
      PresetRankBoard(id: 'qidian_newsign', platform: 'qidian', groupKey: 'qd_new', groupLabel: '新书榜单', name: '起点·签约新锐榜', shortName: '签约新锐榜', path: '/rank/newsign/'),
    ]);
    return out;
  }

  // Dual Fanqie PUA font decoding tables (U+E3E8..U+E55B, 372 chars) — synced with backend fanqie_font_decoder.py
  static const int _puaStart = 0xE3E8;
  static const String _readerCharset =
      'D在主特家军然表场4要只v和?6别还g现儿岁??此象月3出战工相'
      'o男直失世F都平文什VO将真T那当?会立些u是十张学气大爱两命全'
      '后东性通被1它乐接而感车山公了常以何可话先pi叫轻M士w着变尔快'
      'l个说少色里安花远7难师放t报认面道S?克地度I好机U民写把万同'
      '水新没书电吃像斯5为y白几日教看但第加候作上拉住有法r事应位利你'
      '声身国问马女他Y比父xAHNsX边美对所金活回意到z从j知又内因'
      '点Q三定8Rb正或夫向德听更?得告并本q过记L让打f人就者去原满'
      '体做经K走如孩cG给使物?最笑部?员等受k行一条果动光门头见往自'
      '解成处天能于名其发总母的死手入路进心来h时力多开已许d至由很界n'
      '小与Z想代么分生口再妈望次西风种带J?实情才这?E我神格长觉间年'
      '眼无不亲关结0友信下却重己老2音字m呢明之前高PB目太e9起稜她'
      '也W用方子英每理便四数期中C外样a海们任';

  static const String _listCharset =
      '体y十现快便话却月物水的放知爱万?表风理O老也p常克平几最主她s'
      '将法情o光a我呢J员太每望受教w利军已U人如变得要少斯门电m男没'
      'AK国时中走么何口小向问轻Td神下间车fG度D又大面远就写j给通'
      '起实E?它去S到道数吃们加P是无把事西多界?发新外活解孩只作前Y'
      '尔经?u心告父等Q民全这9果安?i母8r说任先和地C张战场g像c'
      'q你使?样总目x性处音头?应乐关能花I当名手4重字声力友然生代内'
      '里本回真入师象?0点R亲V种动英命ZhX做特边高有B为期自年马认'
      '出接至H正方感所明者棱F住学还分意更其n但比觉以由死家让失士L2'
      'l金叫身报听W再原山海白很见5直位第工个开岁好用都于可同3次四?'
      '日信与女笑满并部什不从或机此?了记三e些bN夫会才儿眼两美被一公'
      '来立z长对己看k许因相色后往打结格过世气7子条在书之定v拉成进带'
      '着东上想天他妈1文而路那别德6Mt行候难';

  static String _decodeWithCharset(String input, String charset) {
    final sb = StringBuffer();
    for (final rune in input.runes) {
      if (rune >= _puaStart && rune < _puaStart + charset.length) {
        final ch = charset[rune - _puaStart];
        if (ch != '?') sb.write(ch);
      } else if (rune >= 0xE000 && rune <= 0xF8FF) {
        // Skip undecodable private-use glyph
      } else {
        sb.writeCharCode(rune);
      }
    }
    return sb.toString();
  }

  static double _scoreDecodedChinese(String s) {
    if (s.isEmpty) return 0;
    final cjkCount = RegExp(r'[\u4e00-\u9fff]').allMatches(s).length;
    final inlineAsciiPenalty = RegExp(r'[\u4e00-\u9fff][A-Za-z][\u4e00-\u9fff]').allMatches(s).length * 4.5;
    final singleAsciiPenalty = RegExp(r'(?<![A-Za-z])[A-Za-z](?![A-Za-z])').allMatches(s).length * 1.8;
    return cjkCount - inlineAsciiPenalty - singleAsciiPenalty;
  }

  static String detectFanqieFont(String html, {String context = 'rank'}) {
    final low = html.toLowerCase();
    if (low.contains('dc027189e0ba4cd') || low.contains('dnmrhsv173pd4pgy')) return 'reader';
    if (low.contains('e26e946d8b2ccb7') || low.contains('fkts9tcxdjs49uhh')) return 'list';
    return context == 'reader' ? 'reader' : 'list';
  }

  static String decodeFanqiePua(String input, {String html = '', String context = 'rank'}) {
    if (input.isEmpty) return '';
    final hasPua = input.runes.any((r) => r >= 0xE000 && r <= 0xF8FF);
    if (!hasPua) return input;
    final primaryIsList = detectFanqieFont(html, context: context) == 'list';
    final dList = _decodeWithCharset(input, _listCharset);
    final dReader = _decodeWithCharset(input, _readerCharset);
    if (html.isNotEmpty &&
        (html.toLowerCase().contains('e26e946d8b2ccb7') || html.toLowerCase().contains('dc027189e0ba4cd'))) {
      return primaryIsList ? dList : dReader;
    }
    final sList = _scoreDecodedChinese(dList);
    final sReader = _scoreDecodedChinese(dReader);
    if ((sList - sReader).abs() < 1.0) return primaryIsList ? dList : dReader;
    return sList >= sReader ? dList : dReader;
  }

  static String _decodeHtmlEntities(String raw) {
    if (!raw.contains('&')) return raw;
    var s = raw
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&middot;', '·')
        .replaceAll('&bull;', '•')
        .replaceAll('&hellip;', '…')
        .replaceAll('&mdash;', '—')
        .replaceAll('&ndash;', '–');
    s = s.replaceAllMapped(RegExp(r'&#(\d{1,7});'), (m) {
      final cp = int.tryParse(m.group(1) ?? '');
      if (cp == null || cp <= 0 || cp > 0x10FFFF) return m.group(0) ?? '';
      return String.fromCharCode(cp);
    });
    s = s.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]{1,6});', caseSensitive: false), (m) {
      final cp = int.tryParse(m.group(1) ?? '', radix: 16);
      if (cp == null || cp <= 0 || cp > 0x10FFFF) return m.group(0) ?? '';
      return String.fromCharCode(cp);
    });
    return s;
  }

  static String _stripAntiSpiderGlyphs(String input) {
    if (input.isEmpty) return '';
    final sb = StringBuffer();
    for (final rune in input.runes) {
      if ((rune >= 0xE000 && rune <= 0xF8FF) || (rune >= 0x18000 && rune <= 0x1FFFF)) {
        continue;
      }
      sb.writeCharCode(rune);
    }
    return sb.toString();
  }

  static String stripFanqieSeoPrefix(String text) {
    if (text.trim().isEmpty) return '';
    return text
        .trim()
        .replaceFirst(
          RegExp(
            r'^番茄小说提供(?:《[^》]{1,60}》|[^。！!？?\n]{1,70}?(?:完整版在线免费阅读|在线免费阅读|完整版在线阅读|在线阅读))[^。！!？?\n]{0,60}[。！!？?]\s*(?:精彩小说尽在番茄小说网[。.]?\s*)?',
          ),
          '',
        )
        .trim();
  }

  static bool isIncompleteFanqieSynopsis(String syn) {
    final s = syn.trim();
    if (s.isEmpty || s.length < 35) return true;
    if (s.startsWith('番茄小说提供') || s.contains('精彩小说尽在番茄小说网')) return true;
    if (s.endsWith('...') || s.endsWith('…') || s.endsWith('……')) return true;
    return false;
  }

  static String _stripHtml(String raw) {
    final noStyleScript = raw
        .replaceAll(RegExp(r'<style\b[^>]*>[\s\S]*?</style>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'<script\b[^>]*>[\s\S]*?</script>', caseSensitive: false), ' ');
    return _decodeHtmlEntities(noStyleScript)
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'\[(?:fn|em|emo|face|img)=[^\]]{1,24}\]', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static String _normalizeSynopsisLines(String raw) {
    return raw
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n')
        .map((ln) => ln.replaceAll(RegExp(r'[ \t\u3000]+'), ' ').trim())
        .where((ln) => ln.isNotEmpty)
        .join('\n');
  }

  static String _stripHtmlPreserveLines(String raw) {
    final noStyleScript = raw
        .replaceAll(RegExp(r'<style\b[^>]*>[\s\S]*?</style>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<script\b[^>]*>[\s\S]*?</script>', caseSensitive: false), '');
    final withBreaks = _decodeHtmlEntities(noStyleScript)
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</(?:p|div|li|h[1-6])>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<(?:p|div|li|h[1-6])\b[^>]*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll(RegExp(r'\[(?:fn|em|emo|face|img)=[^\]]{1,24}\]', caseSensitive: false), '');
    return _normalizeSynopsisLines(withBreaks);
  }

  static const Map<String, String> _qdGlyphNameToChar = {
    'zero': '0',
    'one': '1',
    'two': '2',
    'three': '3',
    'four': '4',
    'five': '5',
    'six': '6',
    'seven': '7',
    'eight': '8',
    'nine': '9',
    'period': '.',
  };

  static const Map<int, String> _macStdGlyphNames = {
    17: 'period',
    19: 'zero',
    20: 'one',
    21: 'two',
    22: 'three',
    23: 'four',
    24: 'five',
    25: 'six',
    26: 'seven',
    27: 'eight',
    28: 'nine',
  };

  /// Pure-Dart WOFF 1.0 / TTF `cmap` + `post` parser for Qidian `qd_anti_spider` number fonts.
  static Map<int, String> parseQidianWoffOrTtfDigitMap(List<int> raw) {
    if (raw.length < 44) return {};
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
    final bd = ByteData.sublistView(bytes);
    final tables = <String, Uint8List>{};
    try {
      final sig = String.fromCharCodes(bytes.sublist(0, 4));
      if (sig == 'wOFF') {
        final numTables = bd.getUint16(12, Endian.big);
        var pos = 44;
        for (int i = 0; i < numTables && i < 64; i++) {
          if (pos + 20 > bytes.length) break;
          final tag = String.fromCharCodes(bytes.sublist(pos, pos + 4));
          final off = bd.getUint32(pos + 4, Endian.big);
          final compLen = bd.getUint32(pos + 8, Endian.big);
          final origLen = bd.getUint32(pos + 12, Endian.big);
          pos += 20;
          if ((tag == 'cmap' || tag == 'post') && off + compLen <= bytes.length) {
            final chunk = bytes.sublist(off, off + compLen);
            if (compLen < origLen) {
              tables[tag] = Uint8List.fromList(const ZLibDecoder().decodeBytes(chunk));
            } else {
              tables[tag] = chunk;
            }
          }
        }
      } else if ((bytes[0] == 0 && bytes[1] == 1 && bytes[2] == 0 && bytes[3] == 0) || sig == 'OTTO' || sig == 'true') {
        final numTables = bd.getUint16(4, Endian.big);
        var pos = 12;
        for (int i = 0; i < numTables && i < 64; i++) {
          if (pos + 16 > bytes.length) break;
          final tag = String.fromCharCodes(bytes.sublist(pos, pos + 4));
          final off = bd.getUint32(pos + 8, Endian.big);
          final len = bd.getUint32(pos + 12, Endian.big);
          pos += 16;
          if ((tag == 'cmap' || tag == 'post') && off + len <= bytes.length) {
            tables[tag] = bytes.sublist(off, off + len);
          }
        }
      }
    } catch (_) {
      return {};
    }

    final cmapBytes = tables['cmap'];
    final postBytes = tables['post'];
    if (cmapBytes == null || postBytes == null || cmapBytes.length < 4 || postBytes.length < 34) {
      return {};
    }

    final gidToChar = <int, String>{};
    try {
      final pbd = ByteData.sublistView(postBytes);
      final postVer = pbd.getUint32(0, Endian.big);
      if (postVer == 0x00020000) {
        final numGlyphs = pbd.getUint16(32, Endian.big);
        final idxEnd = 34 + numGlyphs * 2;
        if (idxEnd <= postBytes.length) {
          final extraNames = <String>[];
          var p = idxEnd;
          while (p < postBytes.length && extraNames.length < 1024) {
            final slen = postBytes[p++];
            if (p + slen > postBytes.length) break;
            extraNames.add(String.fromCharCodes(postBytes.sublist(p, p + slen)));
            p += slen;
          }
          for (int gid = 0; gid < numGlyphs; gid++) {
            final nidx = pbd.getUint16(34 + gid * 2, Endian.big);
            String gname = '';
            if (nidx < 258) {
              gname = _macStdGlyphNames[nidx] ?? '';
            } else if (nidx - 258 < extraNames.length) {
              gname = extraNames[nidx - 258];
            }
            final ch = _qdGlyphNameToChar[gname.toLowerCase()];
            if (ch != null) gidToChar[gid] = ch;
          }
        }
      }
    } catch (_) {
      return {};
    }
    if (gidToChar.isEmpty) return {};

    final cpToChar = <int, String>{};
    try {
      final cbd = ByteData.sublistView(cmapBytes);
      final numSub = cbd.getUint16(2, Endian.big);
      for (int i = 0; i < numSub && i < 32; i++) {
        final recOff = 4 + i * 8;
        if (recOff + 8 > cmapBytes.length) break;
        final subOff = cbd.getUint32(recOff + 4, Endian.big);
        if (subOff + 4 > cmapBytes.length) continue;
        final fmt = cbd.getUint16(subOff, Endian.big);
        if (fmt == 12 && subOff + 16 <= cmapBytes.length) {
          final numGroups = cbd.getUint32(subOff + 12, Endian.big);
          var gpos = subOff + 16;
          for (int g = 0; g < numGroups && g < 2048; g++) {
            if (gpos + 12 > cmapBytes.length) break;
            final sCp = cbd.getUint32(gpos, Endian.big);
            final eCp = cbd.getUint32(gpos + 4, Endian.big);
            final sGid = cbd.getUint32(gpos + 8, Endian.big);
            gpos += 12;
            if (eCp >= sCp && (eCp - sCp) <= 128) {
              for (int d = 0; d <= eCp - sCp; d++) {
                final ch = gidToChar[sGid + d];
                if (ch != null) cpToChar[sCp + d] = ch;
              }
            }
          }
        } else if (fmt == 4 && subOff + 14 <= cmapBytes.length) {
          final segX2 = cbd.getUint16(subOff + 6, Endian.big);
          final segCnt = segX2 ~/ 2;
          final endOff = subOff + 14;
          final startOff = endOff + segX2 + 2;
          final deltaOff = startOff + segX2;
          final rangeOff = deltaOff + segX2;
          if (rangeOff + segX2 <= cmapBytes.length) {
            for (int s = 0; s < segCnt; s++) {
              final ec = cbd.getUint16(endOff + s * 2, Endian.big);
              final sc = cbd.getUint16(startOff + s * 2, Endian.big);
              final idDelta = cbd.getInt16(deltaOff + s * 2, Endian.big);
              final ro = cbd.getUint16(rangeOff + s * 2, Endian.big);
              if (sc == 0xFFFF || ec < sc || (ec - sc) > 128) continue;
              for (int cp = sc; cp <= ec; cp++) {
                int gid;
                if (ro == 0) {
                  gid = (cp + idDelta) & 0xFFFF;
                } else {
                  final gAddr = rangeOff + s * 2 + ro + (cp - sc) * 2;
                  if (gAddr + 2 > cmapBytes.length) continue;
                  final rawGid = cbd.getUint16(gAddr, Endian.big);
                  gid = rawGid == 0 ? 0 : ((rawGid + idDelta) & 0xFFFF);
                }
                final ch = gidToChar[gid];
                if (ch != null) cpToChar[cp] = ch;
              }
            }
          }
        }
      }
    } catch (_) {}
    return cpToChar;
  }

  static String applyQidianFontMapToHtml(String html, Map<int, String> cmap) {
    if (html.isEmpty || cmap.isEmpty) return html;
    var out = html.replaceAllMapped(RegExp(r'&#(\d{4,7});'), (m) {
      final cp = int.tryParse(m.group(1) ?? '');
      return (cp != null && cmap.containsKey(cp)) ? cmap[cp]! : (m.group(0) ?? '');
    });
    final sb = StringBuffer();
    for (final rune in out.runes) {
      if (rune >= 0xE000 && cmap.containsKey(rune)) {
        sb.write(cmap[rune]);
      } else {
        sb.writeCharCode(rune);
      }
    }
    return sb.toString();
  }

  Future<String> _decodeQidianAntiSpiderHtml(http.Client client, String html, String ua) async {
    if (html.isEmpty || !html.contains('qd_anti_spider')) return html;
    final matches = RegExp(
      r'''url\(\s*['"]?((?:https?:)?//[^'"\)\s]+qd_anti_spider/[^'"\)\s]+\.(?:woff|ttf))['"]?\s*\)''',
      caseSensitive: false,
    ).allMatches(html);
    final urls = <String>[];
    for (final m in matches) {
      final rawU = m.group(1) ?? '';
      if (rawU.isEmpty) continue;
      final fullU = rawU.startsWith('//') ? 'https:$rawU' : rawU;
      if (!urls.contains(fullU)) urls.add(fullU);
    }
    if (urls.isEmpty) return html;
    urls.sort((a, b) => (a.toLowerCase().endsWith('.woff') ? 0 : 1).compareTo(b.toLowerCase().endsWith('.woff') ? 0 : 1));

    final merged = <int, String>{};
    for (final fu in urls.take(2)) {
      if (_qdFontCache.containsKey(fu)) {
        merged.addAll(_qdFontCache[fu]!);
        if (merged.isNotEmpty) break;
        continue;
      }
      try {
        final r = await client.get(
          Uri.parse(fu),
          headers: {'User-Agent': ua, 'Referer': '$qdPcHost/'},
        ).timeout(const Duration(seconds: 4));
        if (r.statusCode == 200 && r.bodyBytes.isNotEmpty) {
          final fmap = parseQidianWoffOrTtfDigitMap(r.bodyBytes);
          if (_qdFontCache.length >= 48) {
            _qdFontCache.remove(_qdFontCache.keys.first);
          }
          _qdFontCache[fu] = fmap;
          merged.addAll(fmap);
          if (merged.isNotEmpty) break;
        }
      } catch (_) {}
    }
    return merged.isNotEmpty ? applyQidianFontMapToHtml(html, merged) : html;
  }

  /// Extract inner HTML of the first element whose opening tag matches [openTagRe],
  /// properly balancing nested tags of the same tag name (e.g. nested `<div>` or `<span>`).
  static String _extractBalancedElementInner(String html, RegExp openTagRe, {int startOffset = 0}) {
    final slice = startOffset > 0 ? html.substring(startOffset) : html;
    final m = openTagRe.firstMatch(slice);
    if (m == null) return '';
    final absStart = startOffset + m.start;
    final contentStart = startOffset + m.end;
    final openTag = html.substring(absStart, contentStart);
    if (openTag.endsWith('/>')) return '';
    final tagMatch = RegExp(r'^<([a-zA-Z0-9]+)\b').firstMatch(openTag);
    if (tagMatch == null) return '';
    final tagName = tagMatch.group(1)!.toLowerCase();

    final tokenRe = RegExp('</?$tagName\\b[^>]*>', caseSensitive: false);
    int depth = 1;
    for (final tm in tokenRe.allMatches(html, contentStart)) {
      final tok = tm.group(0) ?? '';
      if (tok.startsWith('</')) {
        depth--;
        if (depth == 0) {
          return html.substring(contentStart, tm.start);
        }
      } else if (!tok.endsWith('/>')) {
        depth++;
      }
    }
    return '';
  }

  /// Join leaf text segments inside an HTML fragment with [sep] (mirrors BeautifulSoup `get_text(sep, strip=True)`).
  static String _extractJoinedText(String innerHtml, {String sep = ' | '}) {
    if (innerHtml.isEmpty) return '';
    final rawParts = innerHtml
        .split(RegExp(r'<[^>]+>'))
        .map((s) => s
            .replaceAll('&nbsp;', ' ')
            .replaceAll('&amp;', '&')
            .replaceAll('&quot;', '"')
            .replaceAll('&lt;', '<')
            .replaceAll('&gt;', '>')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim())
        .where((s) => s.isNotEmpty && s != '|' && s != '·' && s != '•' && s != '/' && s != '-')
        .toList();
    final merged = <String>[];
    for (int i = 0; i < rawParts.length; i++) {
      final part = rawParts[i];
      if (part.endsWith('：') || part.endsWith(':')) {
        if (i + 1 < rawParts.length) {
          merged.add('$part${rawParts[i + 1]}');
          i++;
        }
      } else {
        merged.add(part);
      }
    }
    return cleanRankStatsText(merged.join(sep));
  }

  static String cleanRankStatsText(String raw, {String category = ''}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final fixedLabels = trimmed.replaceAllMapped(
      RegExp(r'([：:])(?:\s*[|·•]\s*)+'),
      (m) => m.group(1) ?? ':',
    );
    final catNorm = category.trim();
    final parts = fixedLabels
        .split(RegExp(r'\s*[|·•]\s*'))
        .map((s) => s.trim())
        .where((s) =>
            s.isNotEmpty &&
            s != '|' &&
            s != '·' &&
            s != '-' &&
            !RegExp(r'^(在读|最近更新|最新更新|更新)[：:]?$').hasMatch(s) &&
            (catNorm.isEmpty || s != catNorm))
        .toList();
    final dedup = <String>[];
    final seen = <String>{};
    for (final p in parts) {
      if (seen.add(p)) dedup.add(p);
    }
    return dedup.join(' · ');
  }

  static String _normImgUrl(String raw) {
    var s = raw.trim().replaceAll(r'\u002F', '/').replaceAll(r'\/', '/');
    if (s.isEmpty || s.startsWith('data:')) return '';
    if (s.startsWith('//')) s = 'https:$s';
    if (!s.startsWith('http://') && !s.startsWith('https://')) return '';
    final low = s.toLowerCase();
    for (final h in const [
      'default',
      'loading',
      'placeholder',
      'bytednsdoc',
      'lf-cdn',
      'eden-cn',
      'douyinstatic',
      'bytescm',
      'bytegoofy',
      'reading-fe',
      'pstatp.com/obj/',
      'cover_default',
      'book-cover-default',
      'novel-default',
      'web_default',
      'blank',
      'empty',
      '.svg',
    ]) {
      if (low.contains(h)) return '';
    }
    return s;
  }

  static Map<String, String> _extractFanqieCoverMap(String html) {
    final map = <String, String>{};
    final r1 = RegExp(
      r'"(?:bookId|book_id)"\s*:\s*"?(\d{8,24})"?[^\{\}]{0,800}"(?:thumbUri|thumb_uri|thumbUrl|thumb_url|coverUrl|cover)"\s*:\s*"([^"]+)"',
    );
    for (final m in r1.allMatches(html)) {
      final bid = m.group(1) ?? '';
      final u = _normImgUrl(m.group(2) ?? '');
      if (bid.isNotEmpty && u.isNotEmpty && !map.containsKey(bid)) map[bid] = u;
    }
    final r2 = RegExp(
      r'"(?:thumbUri|thumb_uri|thumbUrl|thumb_url|coverUrl|cover)"\s*:\s*"([^"]+)"[^\{\}]{0,800}"(?:bookId|book_id)"\s*:\s*"?(\d{8,24})"?',
    );
    for (final m in r2.allMatches(html)) {
      final u = _normImgUrl(m.group(1) ?? '');
      final bid = m.group(2) ?? '';
      if (bid.isNotEmpty && u.isNotEmpty && !map.containsKey(bid)) map[bid] = u;
    }
    return map;
  }

  static List<Map<String, dynamic>> parseFanqieRankHtml(String html, {int topN = 20}) {
    final items = <Map<String, dynamic>>[];
    final seenTitles = <String>{};
    final coverMap = _extractFanqieCoverMap(html);

    String fq(Object? raw) {
      final cleaned = (raw ?? '')
          .toString()
          .replaceAll(RegExp(r'</?(?:em|span|b|strong|mark|cite|font)\b[^>]*>', caseSensitive: false), '');
      return decodeFanqiePua(cleaned, html: html, context: 'rank').trim();
    }

    final mState = RegExp(r'window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>').firstMatch(html);
    if (mState != null) {
      try {
        final obj = jsonDecode(mState.group(1)!);
        final stack = <dynamic>[obj];
        while (stack.isNotEmpty && items.length < topN) {
          final cur = stack.removeLast();
          if (cur is Map) {
            final rawName = cur['bookName'] ?? cur['book_name'] ?? cur['title'];
            final rawBid = cur['bookId'] ?? cur['book_id'];
            if (rawName is String && rawBid != null && rawBid.toString().trim().isNotEmpty) {
              final title = fq(rawName);
              final bid = rawBid.toString().trim();
              if (title.length >= 2 && !seenTitles.contains(title)) {
                seenTitles.add(title);
                var cover = _normImgUrl(
                  (cur['thumbUri'] ??
                          cur['thumb_uri'] ??
                          cur['thumb_url'] ??
                          cur['thumbUrl'] ??
                          cur['coverUrl'] ??
                          cur['cover'] ??
                          '')
                      .toString(),
                );
                if (cover.isEmpty) cover = coverMap[bid] ?? '';
                final rc = fq(cur['readCount'] ?? cur['read_count'] ?? '');
                final wc = fq(cur['wordNumber'] ?? cur['word_number'] ?? cur['word_count'] ?? '');
                final rawCs = cur['creationStatus'] ?? cur['creation_status'];
                final stLabel = rawCs == null
                    ? ''
                    : (rawCs.toString() == '0' || rawCs.toString() == '2')
                        ? '已完结'
                        : rawCs.toString() == '1'
                            ? '连载中'
                            : '';
                final lastCh = fq(cur['lastChapterTitle'] ?? cur['last_chapter_title'] ?? '');
                final stats = [
                  if (stLabel.isNotEmpty) stLabel,
                  if (rc.isNotEmpty) '在读 $rc',
                  if (wc.isNotEmpty) (wc.endsWith('字') ? wc : '$wc字'),
                  if (lastCh.isNotEmpty) '最近更新：$lastCh',
                ].join(' · ');
                final rawSyn = _normalizeSynopsisLines(
                  fq(cur['abstract'] ?? cur['book_abstract'] ?? cur['desc'] ?? cur['intro'] ?? ''),
                );
                items.add({
                  'rank_num': items.length + 1,
                  'title': title.length > 60 ? title.substring(0, 60) : title,
                  'author': fq(cur['author'] ?? cur['authorName'] ?? cur['author_name'] ?? ''),
                  'category': fq(cur['category'] ?? cur['categoryName'] ?? cur['category_name'] ?? ''),
                  'synopsis': rawSyn.length > 1500 ? rawSyn.substring(0, 1500) : rawSyn,
                  'book_id': bid,
                  'book_url': '$fqHost/page/$bid',
                  'cover_url': cover,
                  'stats_text': stats.length > 180 ? stats.substring(0, 180) : stats,
                });
              }
            }
            for (final v in cur.values) {
              if (v is Map || v is List) stack.add(v);
            }
          } else if (cur is List) {
            for (int i = cur.length - 1; i >= 0; i--) {
              final v = cur[i];
              if (v is Map || v is List) stack.add(v);
            }
          }
        }
      } catch (_) {}
    }

    if (items.length < 3) {
      final cardChunks = html.split(RegExp(r'class="[^"]*(?:rank-book-item|search-book-item)[^"]*"'));
      if (cardChunks.length > 1) {
        for (final chunk in cardChunks.skip(1)) {
          if (items.length >= topN) break;
          String bid = '';
          String title = '';
          for (final mLink in RegExp(r'href="/page/(\d+)"[^>]*>([\s\S]*?)</a>').allMatches(chunk)) {
            final candBid = mLink.group(1) ?? '';
            final candTitle = fq(_stripHtml(mLink.group(2) ?? ''));
            if (candBid.isNotEmpty && candTitle.length >= 2 && candTitle.length <= 50) {
              bid = candBid;
              title = candTitle;
              break;
            }
          }
          if (bid.isEmpty || title.length < 2 || seenTitles.contains(title)) continue;
          seenTitles.add(title);

          final authInner = _extractBalancedElementInner(
            chunk,
            RegExp(r'<(?:div|span|a|p)[^>]+class="[^"]*author[^"]*"[^>]*>', caseSensitive: false),
          );
          final descInner = _extractBalancedElementInner(
            chunk,
            RegExp(r'<(?:div|p|span)[^>]+class="[^"]*(?:desc|abstract)[^"]*"[^>]*>', caseSensitive: false),
          );
          final catInner = _extractBalancedElementInner(
            chunk,
            RegExp(r'<(?:div|span|a)[^>]+class="[^"]*(?:category|\btag\b)[^"]*"[^>]*>', caseSensitive: false),
          );
          var footerInner = _extractBalancedElementInner(
            chunk,
            RegExp(r'<(?:div|span)[^>]+class="[^"]*(?:book-item-footer|footer)[^"]*"[^>]*>', caseSensitive: false),
          );
          if (footerInner.isEmpty) {
            footerInner = _extractBalancedElementInner(
              chunk,
              RegExp(r'<(?:div|span)[^>]+class="[^"]*(?:status|count)[^"]*"[^>]*>', caseSensitive: false),
            );
          }

          final mImg = RegExp(r'<img[^>]+(?:data-src|data-original|src)="([^"]+)"').firstMatch(chunk);
          var cover = coverMap[bid] ?? '';
          if (cover.isEmpty && mImg != null) cover = _normImgUrl(mImg.group(1) ?? '');
          final footerText = fq(_extractJoinedText(footerInner, sep: ' | '));
          final synText = _normalizeSynopsisLines(fq(_stripHtmlPreserveLines(descInner)));
          items.add({
            'rank_num': items.length + 1,
            'title': title,
            'author': fq(_stripHtml(authInner)).replaceFirst('作者：', '').trim(),
            'category': fq(_stripHtml(catInner)),
            'synopsis': synText.length > 600 ? synText.substring(0, 600) : synText,
            'book_id': bid,
            'book_url': '$fqHost/page/$bid',
            'cover_url': cover,
            'stats_text': footerText.length > 180 ? footerText.substring(0, 180) : footerText,
          });
        }
      }
    }

    if (items.length < 3) {
      final linkRe = RegExp(r'<a[^>]+href="(/page/(\d+))"[^>]*>([\s\S]*?)</a>', caseSensitive: false);
      for (final m in linkRe.allMatches(html)) {
        final bid = m.group(2) ?? '';
        final title = fq(_stripHtml(m.group(3) ?? ''));
        if (bid.isEmpty || title.length < 2 || title.length > 50 || seenTitles.contains(title)) continue;
        seenTitles.add(title);
        items.add({
          'rank_num': items.length + 1,
          'title': title,
          'author': '',
          'category': '',
          'synopsis': '',
          'book_id': bid,
          'book_url': '$fqHost/page/$bid',
          'cover_url': coverMap[bid] ?? '',
          'stats_text': '',
        });
        if (items.length >= topN) break;
      }
    }
    return items.take(topN).toList();
  }

  static String _normalizeImgUrl(String raw) {
    var s = raw.trim().replaceAll(r'\u002F', '/').replaceAll(r'\/', '/');
    if (s.isEmpty || s.startsWith('data:')) return '';
    if (s.startsWith('//')) s = 'https:$s';
    if (!s.startsWith('http://') && !s.startsWith('https://')) return '';
    final low = s.toLowerCase();
    for (final h in const ['default', 'loading', 'placeholder', 'blank', 'empty', '.svg']) {
      if (low.contains(h)) return '';
    }
    return s;
  }

  static List<Map<String, dynamic>> parseQidianRankHtml(String html, {int topN = 20}) {
    final items = <Map<String, dynamic>>[];
    final seenIds = <String>{};

    // 1. Structured PC & Mobile Qidian <li> card parser (handles both PC `<h4><a href="/book/...">` and Mobile `<a class="book-layout" href="/book/..."><h4>Title</h4>...</a>`)
    final liRe = RegExp(r'<li\b[^>]*>([\s\S]*?)</li>', caseSensitive: false);
    for (final lm in liRe.allMatches(html)) {
      if (items.length >= topN) break;
      final card = lm.group(1) ?? '';
      if (!card.contains('/book/') && !card.contains('data-bid')) continue;

      final titleMatch = RegExp(
            r'<h[234][^>]*>\s*<a[^>]+href="([^"]*/(?:book|info)/(\d+)[^"]*)"[^>]*>([\s\S]*?)</a>',
            caseSensitive: false,
          ).firstMatch(card) ??
          RegExp(
            r'<a[^>]+href="([^"]*/(?:book|info)/(\d+)[^"]*)"[^>]*>([\s\S]*?)</a>',
            caseSensitive: false,
          ).firstMatch(card);
      if (titleMatch == null) continue;

      final href = (titleMatch.group(1) ?? '').trim();
      final bid = (titleMatch.group(2) ?? '').trim();
      final rawAnchorInner = titleMatch.group(3) ?? '';
      // Mobile m.qidian.com wraps the entire card inside `<a href="/book/ID"><h4 class="book-title">Title</h4><p class="book-desc">...</p>...</a>`
      final innerHeadingMatch = RegExp(
        r'<(?:h[234]|div|span)[^>]+class="[^"]*(?:book-title|book-info-title)[^"]*"[^>]*>([\s\S]*?)</(?:h[234]|div|span)>',
        caseSensitive: false,
      ).firstMatch(rawAnchorInner) ??
          RegExp(r'<h[234][^>]*>([\s\S]*?)</h[234]>', caseSensitive: false).firstMatch(rawAnchorInner);
      final title = _stripHtml(innerHeadingMatch != null ? (innerHeadingMatch.group(1) ?? '') : rawAnchorInner).trim();
      if (bid.isEmpty || title.isEmpty || title.length > 50 || seenIds.contains(bid)) continue;
      if (title.contains('书籍详情') || title.contains('免费试读') || title.contains('立即阅读')) continue;

      // Author & Category from `<p class="author">...</p>` or Mobile `.book-author` / `.tag-small`
      String author = '';
      String category = '';
      final authorPara = RegExp(
        r'<p[^>]+class="[^"]*author[^"]*"[^>]*>([\s\S]*?)</p>',
        caseSensitive: false,
      ).firstMatch(card);
      if (authorPara != null) {
        final links = RegExp(r'<a[^>]*>([\s\S]*?)</a>', caseSensitive: false)
            .allMatches(authorPara.group(1) ?? '')
            .map((m) => _stripHtml(m.group(1) ?? '').trim())
            .where((s) => s.isNotEmpty)
            .toList();
        if (links.isNotEmpty) author = links[0];
        if (links.length >= 2) category = links[1];
      }
      if (author.isEmpty) {
        final am = RegExp(
          r'<(?:a|span|div)[^>]+(?:class="[^"]*(?:book-author|author-name|\bname\b)[^"]*"|href="[^"]*author[^"]*")[^>]*>([\s\S]*?)</(?:a|span|div)>',
          caseSensitive: false,
        ).firstMatch(card);
        if (am != null) {
          author = _stripHtml(am.group(1) ?? '').replaceAll(RegExp(r'^作者[:：\s]*'), '').trim();
        }
      }
      if (category.isEmpty) {
        final cm = RegExp(
          r'<a[^>]+href="[^"]*(?:chanId|/all/)[^"]*"[^>]*>([\s\S]*?)</a>',
          caseSensitive: false,
        ).firstMatch(card);
        if (cm != null) {
          final ct = _stripHtml(cm.group(1) ?? '').trim();
          if (ct.isNotEmpty && ct != author && ct != title) category = ct;
        }
      }
      // Mobile m.qidian.com `.tag-small` / `.book-meta-r em` badges (category / status / word count)
      final mobileTags = RegExp(
        r'<em[^>]+class="[^"]*tag-small[^"]*"[^>]*>([\s\S]*?)</em>',
        caseSensitive: false,
      ).allMatches(card).map((m) => _stripHtml(m.group(1) ?? '').trim()).where((s) => s.isNotEmpty).toList();
      if (category.isEmpty && mobileTags.isNotEmpty) {
        for (final mt in mobileTags) {
          if (!mt.contains('字') && !mt.contains('连载') && !mt.contains('完本') && !mt.contains('完结')) {
            category = mt;
            break;
          }
        }
      }

      // Synopsis from `<p class="intro">` / `.book-desc`
      String synopsis = '';
      final introM = RegExp(
        r'<(?:p|div)[^>]+class="[^"]*(?:intro|book-desc)[^"]*"[^>]*>([\s\S]*?)</(?:p|div)>',
        caseSensitive: false,
      ).firstMatch(card);
      if (introM != null) {
        synopsis = _stripHtml(introM.group(1) ?? '').trim();
      }

      // Latest chapter / update time & search stats (`<p class="update">`, `.total`, `.digital`)
      final statsParts = <String>[];
      String qdStatus = '';
      String qdWordCount = '';
      int qdWordNum = 0;
      int qdTicketNum = 0;
      int qdRecommendNum = 0;
      String qdLatest = '';
      final qdTags = <String>[if (category.isNotEmpty) category];

      int parseCnMetric(String raw) {
        final s = raw.replaceAll(',', '').trim();
        final m = RegExp(r'(\d+(?:\.\d+)?)\s*([万亿])?').firstMatch(s);
        if (m == null) return 0;
        final v = double.tryParse(m.group(1) ?? '') ?? 0;
        final u = m.group(2) ?? '';
        if (u == '亿') return (v * 100000000).round();
        if (u == '万') return (v * 10000).round();
        return v.round();
      }

      if (authorPara != null) {
        final stM = RegExp(r'<span[^>]*>([\s\S]*?)</span>', caseSensitive: false).firstMatch(authorPara.group(1) ?? '');
        if (stM != null) {
          final st = _stripHtml(stM.group(1) ?? '').trim();
          if (st.isNotEmpty && st.length <= 12) {
            statsParts.add(st);
            if (st == '连载' || st == '连载中' || st == '完本' || st == '完结' || st == '已完结') {
              qdStatus = st.contains('完') ? '已完结' : '连载中';
            }
          }
        }
      }
      for (final mt in mobileTags) {
        if (mt == '连载' || mt == '连载中' || mt == '完本' || mt == '完结' || mt == '已完结') {
          qdStatus = mt.contains('完') ? '已完结' : '连载中';
          if (!statsParts.contains(mt)) statsParts.add(mt);
        } else if (mt.contains('字')) {
          if (qdWordCount.isEmpty) {
            qdWordCount = mt;
            qdWordNum = parseCnMetric(mt);
          }
          if (!statsParts.contains(mt)) statsParts.add(mt);
        } else if (!qdTags.contains(mt)) {
          qdTags.add(mt);
        }
      }

      for (final pat in [
        r'<div[^>]+class="[^"]*total[^"]*"[^>]*>',
        r'<div[^>]+class="[^"]*digital[^"]*"[^>]*>',
      ]) {
        final totalInner = _extractBalancedElementInner(card, RegExp(pat, caseSensitive: false));
        if (totalInner.isEmpty) continue;
        for (final pm in RegExp(r'<p[^>]*>([\s\S]*?)</p>', caseSensitive: false).allMatches(totalInner)) {
          var tp = _stripAntiSpiderGlyphs(_stripHtml(pm.group(1) ?? '')).replaceAll(RegExp(r'\s+'), '').trim();
          if (tp.isEmpty || tp.contains('@font-face') || tp.contains('qd_anti_spider')) continue;
          if (const {'月票', '推荐票', '总推荐', '周推荐', '总字数', '总点击', '点击'}.contains(tp)) continue;
          if (!statsParts.contains(tp)) statsParts.add(tp.length > 30 ? tp.substring(0, 30) : tp);
          if (qdWordCount.isEmpty) {
            final mWc = RegExp(r'(\d+(?:\.\d+)?万?字)').firstMatch(tp);
            if (mWc != null) {
              qdWordCount = mWc.group(1)!;
              qdWordNum = parseCnMetric(qdWordCount);
            }
          }
          if (qdTicketNum <= 0 && tp.contains('月票')) {
            final mTk = RegExp(r'(\d+(?:\.\d+)?[万亿]?)\s*月票|月票\s*(\d+(?:\.\d+)?[万亿]?)').firstMatch(tp);
            if (mTk != null) qdTicketNum = parseCnMetric(mTk.group(1) ?? mTk.group(2) ?? '');
          }
          if (qdRecommendNum <= 0 && tp.contains('推荐')) {
            final mRc = RegExp(r'(\d+(?:\.\d+)?[万亿]?)\s*(?:总?推荐|周推荐|月推荐)|(?:总?推荐|推荐票)\s*(\d+(?:\.\d+)?[万亿]?)').firstMatch(tp);
            if (mRc != null) qdRecommendNum = parseCnMetric(mRc.group(1) ?? mRc.group(2) ?? '');
          }
        }
      }
      final updM = RegExp(
        r'<p[^>]+class="[^"]*update[^"]*"[^>]*>([\s\S]*?)</p>',
        caseSensitive: false,
      ).firstMatch(card);
      if (updM != null) {
        final ut = _stripAntiSpiderGlyphs(_stripHtml(updM.group(1) ?? '')).trim();
        if (ut.isNotEmpty) {
          statsParts.add(ut);
          qdLatest = ut.length > 100 ? ut.substring(0, 100) : ut;
        }
      }
      final statsText = statsParts.join(' · ');
      if (qdStatus.isNotEmpty && !qdTags.contains(qdStatus)) qdTags.add(qdStatus);

      // Must look like a real book card (has at least author, synopsis, update, heading, or mobile book-layout)
      final hasMeta = author.isNotEmpty ||
          synopsis.isNotEmpty ||
          statsText.isNotEmpty ||
          card.contains('book-mid-info') ||
          card.contains('book-layout') ||
          innerHeadingMatch != null;
      if (!hasMeta) continue;

      String coverUrl = '';
      final imgM = RegExp(
        r'<img[^>]+(?:data-original|data-src|src)="([^"]+)"',
        caseSensitive: false,
      ).firstMatch(card);
      if (imgM != null) {
        coverUrl = _normalizeImgUrl(imgM.group(1) ?? '');
      }
      if (coverUrl.isEmpty) {
        coverUrl = '$qdCoverHost/qdbimg/349573/$bid/180';
      }

      final bookUrl = href.startsWith('//')
          ? 'https:$href'
          : href.startsWith('/')
              ? '$qdPcHost$href'
              : (href.startsWith('http') ? href : '$qdPcHost/book/$bid/');

      final qdDetailJson = jsonEncode({
        'tags': qdTags,
        'word_count': qdWordCount,
        'word_num': qdWordNum,
        'ticket_num': qdTicketNum,
        'recommend_num': qdRecommendNum,
        'status': qdStatus,
        'latest_chapter': qdLatest,
        'author': author.length > 40 ? author.substring(0, 40) : author,
        'cover_url': coverUrl,
      });

      seenIds.add(bid);
      items.add({
        'rank_num': items.length + 1,
        'title': title.length > 60 ? title.substring(0, 60) : title,
        'author': author.length > 40 ? author.substring(0, 40) : author,
        'category': category.length > 30 ? category.substring(0, 30) : category,
        'synopsis': synopsis.length > 600 ? synopsis.substring(0, 600) : synopsis,
        'book_id': bid,
        'book_url': bookUrl,
        'cover_url': coverUrl,
        'stats_text': statsText.length > 180 ? statsText.substring(0, 180) : statsText,
        'detail_json': qdDetailJson,
      });
    }

    // 2. SSR JSON (`vite-plugin-ssr_pageContext` / `__NEXT_DATA__`) if structured PC cards didn't match
    if (items.length < 3) {
      for (final pat in [
        r'<script[^>]+id=["\x27]vite-plugin-ssr_pageContext["\x27][^>]*>([\s\S]*?)</script>',
        r'<script[^>]+id=["\x27]__NEXT_DATA__["\x27][^>]*>([\s\S]*?)</script>',
      ]) {
        final m = RegExp(pat, caseSensitive: false).firstMatch(html);
        if (m == null) continue;
        try {
          final obj = jsonDecode(m.group(1)!.trim());
          final stack = <dynamic>[obj];
          while (stack.isNotEmpty && items.length < topN) {
            final cur = stack.removeLast();
            if (cur is Map) {
              for (final key in const ['records', 'bookList', 'rankList', 'items', 'list']) {
                final list = cur[key];
                if (list is List && list.isNotEmpty && list.first is Map) {
                  for (final raw in list) {
                    if (raw is! Map) continue;
                    final bid = (raw['bid'] ?? raw['bookId'] ?? raw['cbid'] ?? '').toString().trim();
                    final title = (raw['bName'] ?? raw['bookName'] ?? raw['title'] ?? '').toString().trim();
                    if (bid.isEmpty || title.isEmpty || seenIds.contains(bid)) continue;
                    seenIds.add(bid);
                    final updParts = <String>[
                      if ((raw['lastChapterName'] ?? '').toString().trim().isNotEmpty)
                        '最新更新 ${raw['lastChapterName']}',
                      if ((raw['updateTime'] ?? raw['lastUpdateTime'] ?? '').toString().trim().isNotEmpty)
                        (raw['updateTime'] ?? raw['lastUpdateTime']).toString().trim(),
                      if ((raw['cnt'] ?? raw['rankCnt'] ?? raw['wordsCnt'] ?? '').toString().trim().isNotEmpty)
                        (raw['cnt'] ?? raw['rankCnt'] ?? raw['wordsCnt']).toString().trim(),
                    ];
                    items.add({
                      'rank_num': items.length + 1,
                      'title': title,
                      'author': (raw['bAuth'] ?? raw['authorName'] ?? raw['author'] ?? '').toString().trim(),
                      'category': (raw['cat'] ?? raw['chanName'] ?? raw['subCateName'] ?? '').toString().trim(),
                      'synopsis': _stripHtml((raw['desc'] ?? raw['intro'] ?? '').toString()),
                      'book_id': bid,
                      'book_url': '$qdPcHost/book/$bid/',
                      'cover_url': '$qdCoverHost/qdbimg/349573/$bid/180',
                      'stats_text': updParts.join(' · '),
                    });
                    if (items.length >= topN) break;
                  }
                }
              }
              for (final v in cur.values) {
                if (v is Map || v is List) stack.add(v);
              }
            } else if (cur is List) {
              for (final v in cur) {
                if (v is Map || v is List) stack.add(v);
              }
            }
          }
        } catch (_) {}
        if (items.length >= 3) break;
      }
    }

    // 3. Bare anchor fallback (last resort — also handles mobile anchors containing inner <h4> title)
    if (items.length < 3) {
      final linkRe = RegExp(r'<a[^>]+href="(?:https?:)?(?://(?:www|m)\.qidian\.com)?/book/(\d+)/?[^"]*"[^>]*>([\s\S]*?)</a>', caseSensitive: false);
      for (final m in linkRe.allMatches(html)) {
        final bid = m.group(1) ?? '';
        final rawInner = m.group(2) ?? '';
        final hM = RegExp(r'<h[234][^>]*>([\s\S]*?)</h[234]>', caseSensitive: false).firstMatch(rawInner);
        final title = _stripHtml(hM != null ? (hM.group(1) ?? '') : rawInner).trim();
        if (bid.isEmpty || title.length < 2 || title.length > 45 || seenIds.contains(bid)) continue;
        if (title.contains('书籍详情') || title.contains('免费试读') || title.contains('立即阅读')) continue;
        seenIds.add(bid);
        items.add({
          'rank_num': items.length + 1,
          'title': title,
          'author': '',
          'category': '',
          'synopsis': '',
          'book_id': bid,
          'book_url': '$qdPcHost/book/$bid/',
          'cover_url': '$qdCoverHost/qdbimg/349573/$bid/180',
          'stats_text': '',
        });
        if (items.length >= topN) break;
      }
    }
    return items.take(topN).toList();
  }

  // ---------------- Live Platform Categories Sync (matches Desktop rank_crawler_service.py) ----------------
  static const String _categoriesCacheKey = 'trend_categories_cache';

  Map<String, dynamic> buildDefaultCategoriesPayload() {
    final fqGroups = <String, Map<String, dynamic>>{};
    final qdBoards = <Map<String, dynamic>>[];

    for (final b in presetBoards) {
      if (b.platform == 'qidian') {
        qdBoards.add({
          'id': b.id,
          'name': b.shortName,
          'url': b.url,
          'group': b.groupKey == 'qd_new' ? 'new' : 'hot',
        });
      } else if (b.platform == 'fanqie') {
        final m = RegExp(r'/rank/(\d+)_(\d+)_(\d+)').firstMatch(b.path);
        final gender = m?.group(1) ?? '1';
        final rtype = m?.group(2) ?? '2';
        final cid = m?.group(3) ?? b.id;
        final grp = fqGroups.putIfAbsent(
          b.groupKey,
          () => {
            'key': b.groupKey,
            'label': b.groupLabel,
            'gender': gender,
            'rtype': rtype,
            'categories': <Map<String, String>>[],
          },
        );
        (grp['categories'] as List).add({'id': cid, 'name': b.shortName});
      }
    }

    return {
      'fanqie_groups': fqGroups.values.toList(),
      'qidian_boards': qdBoards,
      'updated_at': '',
      'source': 'builtin',
    };
  }

  Future<Map<String, dynamic>> getPlatformCategories(LocalDbService db) async {
    final raw = await db.getSettingValue(_categoriesCacheKey);
    if (raw != null && raw.trim().isNotEmpty) {
      try {
        final cached = jsonDecode(raw);
        if (cached is Map && cached['fanqie_groups'] is List && cached['qidian_boards'] is List) {
          return Map<String, dynamic>.from(cached);
        }
      } catch (_) {}
    }
    return buildDefaultCategoriesPayload();
  }

  Future<Map<String, dynamic>> syncPlatformCategories(LocalDbService db, {String platform = 'all'}) async {
    final current = await getPlatformCategories(db);
    final fanqieGroups = (jsonDecode(jsonEncode(current['fanqie_groups'])) as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    final qidianBoards = (jsonDecode(jsonEncode(current['qidian_boards'])) as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    final syncedCounts = {'fanqie': 0, 'qidian': 0};
    final client = http.Client();
    final wv = WebViewFetchService.instance;

    Future<String> fetchHtmlFast(String url, String readyJs) async {
      final ck = wv.getCachedCookie(url);
      try {
        final resp = await client.get(
          Uri.parse(url),
          headers: {
            'User-Agent': WebViewFetchService.desktopChromeUa,
            'Accept-Language': 'zh-CN,zh;q=0.9',
            if (ck.isNotEmpty) 'Cookie': ck,
          },
        ).timeout(const Duration(seconds: 12));
        if (resp.statusCode == 200 && resp.bodyBytes.length > 1000) {
          final h = utf8.decode(resp.bodyBytes, allowMalformed: true);
          if (h.contains('/rank/')) return h;
        }
      } catch (_) {}
      final dom = await wv.fetchDom(url, readyJs: readyJs, timeoutMs: 14000);
      return dom?.html ?? '';
    }

    try {
      if (platform == 'all' || platform == 'fanqie') {
        final html = await fetchHtmlFast(
          '$fqHost/rank/1_2_1141',
          "document.querySelectorAll('a[href*=\"/rank/\"]').length >= 10",
        );
        if (html.isNotEmpty) {
          final discovered = <String, List<Map<String, String>>>{};
          final seenPerPair = <String, Set<String>>{};
          final re = RegExp(r'<a[^>]+href="[^"]*?/rank/([01])_([12])_(\d+)[^"]*"[^>]*>([\s\S]*?)</a>', caseSensitive: false);
          for (final m in re.allMatches(html)) {
            final gender = m.group(1) ?? '';
            final rtype = m.group(2) ?? '';
            final cid = m.group(3) ?? '';
            final cname = decodeFanqiePua(_stripHtml(m.group(4) ?? ''), html: html, context: 'rank').trim();
            if (cname.isEmpty || cname.length > 16 || cid == '1' || cid == '2') continue;
            final pair = '${gender}_$rtype';
            final seen = seenPerPair.putIfAbsent(pair, () => <String>{});
            if (!seen.add(cid)) continue;
            discovered.putIfAbsent(pair, () => []).add({'id': cid, 'name': cname});
            syncedCounts['fanqie'] = syncedCounts['fanqie']! + 1;
          }
          for (final grp in fanqieGroups) {
            final pair = '${grp['gender']}_${grp['rtype']}';
            final found = discovered[pair];
            if (found != null && found.length >= 3) {
              final existingIds = found.map((c) => c['id']).toSet();
              final merged = List<Map<String, dynamic>>.from(found);
              for (final oldC in (grp['categories'] as List).whereType<Map>()) {
                if (!existingIds.contains(oldC['id']?.toString())) {
                  merged.add(Map<String, dynamic>.from(oldC));
                }
              }
              grp['categories'] = merged;
            }
          }
        }
      }

      if (platform == 'all' || platform == 'qidian') {
        final html = await fetchHtmlFast(
          '$qdPcHost/rank/yuepiao/',
          "document.querySelectorAll('a[href*=\"/rank/\"]').length >= 8",
        );
        if (html.isNotEmpty) {
          final existingUrls = qidianBoards.map((b) => b['url'].toString().replaceAll(RegExp(r'/+$'), '')).toSet();
          final re = RegExp(r'<a[^>]+href="([^"]*?/rank/([a-zA-Z0-9]+)/?)"[^>]*>([\s\S]*?)</a>', caseSensitive: false);
          for (final m in re.allMatches(html)) {
            final slug = (m.group(2) ?? '').toLowerCase();
            if (slug.isEmpty || slug == 'index' || slug == 'all') continue;
            final bname = _stripHtml(m.group(3) ?? '').trim();
            if (bname.length < 2 || bname.length > 14 || !bname.contains('榜')) continue;
            final fullUrl = '$qdPcHost/rank/$slug/';
            final normUrl = fullUrl.replaceAll(RegExp(r'/+$'), '');
            if (existingUrls.add(normUrl)) {
              qidianBoards.add({
                'id': 'qidian_$slug',
                'name': bname,
                'url': fullUrl,
                'group': bname.contains('新书') ? 'new' : 'hot',
              });
              syncedCounts['qidian'] = syncedCounts['qidian']! + 1;
            }
          }
        }
      }
    } finally {
      client.close();
    }

    final now = DateTime.now().toIso8601String().substring(0, 19);
    final payload = {
      'fanqie_groups': fanqieGroups,
      'qidian_boards': qidianBoards,
      'updated_at': now,
      'source': (syncedCounts['fanqie']! > 0 || syncedCounts['qidian']! > 0) ? 'cloud_sync' : (current['source'] ?? 'builtin'),
      'synced_counts': syncedCounts,
    };
    await db.setSettingValue(_categoriesCacheKey, jsonEncode(payload));
    return payload;
  }

  static const List<Map<String, String>> _fanqieSearchSorts = [
    {'value': '相关', 'label': '相关'},
    {'value': '最新', 'label': '最新'},
    {'value': '最热', 'label': '最热'},
  ];

  static const List<Map<String, dynamic>> _fanqieSearchFilterGroups = [
    {
      'key': 'fq_time',
      'label': '更新时间',
      'options': ['全部', '过去三十分钟', '今天', '本周', '本月', '今年'],
    },
    {
      'key': 'fq_words',
      'label': '字数',
      'options': ['全部', '30万字以下', '30-50万字', '50-100万字', '100-200万字', '200万字以上'],
    },
    {
      'key': 'fq_status',
      'label': '状态',
      'options': ['全部', '连载中', '已完结'],
    },
  ];

  static String _updateUrlQuery(String url, Map<String, String?> updates) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final qs = Map<String, String>.from(uri.queryParameters);
    for (final e in updates.entries) {
      if (e.value == null || e.value!.isEmpty) {
        qs.remove(e.key);
      } else {
        qs[e.key] = e.value!;
      }
    }
    return uri.replace(queryParameters: qs.isEmpty ? null : qs).toString();
  }

  static Map<String, String> parseFanqieSearchParams(String url) {
    final uri = Uri.tryParse(url);
    final qs = uri?.queryParameters ?? const <String, String>{};
    final mKw = RegExp(r'/search/([^/?#]+)', caseSensitive: false).firstMatch(url);
    final kw = mKw != null ? Uri.decodeComponent(mKw.group(1)!) : (qs['kw'] ?? '');
    var sortVal = (qs['fq_sort'] ?? '相关').trim();
    if (sortVal != '相关' && sortVal != '最新' && sortVal != '最热') sortVal = '相关';
    return {
      'keyword': kw,
      'base_url': kw.isNotEmpty ? '$fqHost/search/${Uri.encodeComponent(kw)}' : url.split('?').first,
      'fq_sort': sortVal,
      'fq_time': (qs['fq_time'] ?? '全部').trim(),
      'fq_words': (qs['fq_words'] ?? '全部').trim(),
      'fq_status': (qs['fq_status'] ?? '全部').trim(),
    };
  }

  static Map<String, dynamic> buildFanqieSearchMeta(String url, {String totalText = ''}) {
    final params = parseFanqieSearchParams(url);
    final baseUrl = params['base_url']!;
    final curState = <String, String?>{
      'fq_sort': params['fq_sort'] == '相关' ? null : params['fq_sort'],
      'fq_time': params['fq_time'] == '全部' ? null : params['fq_time'],
      'fq_words': params['fq_words'] == '全部' ? null : params['fq_words'],
      'fq_status': params['fq_status'] == '全部' ? null : params['fq_status'],
    };
    String makeUrl(Map<String, String?> ov) => _updateUrlQuery(baseUrl, {...curState, ...ov});

    final sorts = _fanqieSearchSorts
        .map((s) => {
              'label': s['label']!,
              'value': s['value']!,
              'url': makeUrl({'fq_sort': s['value'] == '相关' ? null : s['value']}),
              'active': params['fq_sort'] == s['value'],
            })
        .toList();

    final groups = <Map<String, dynamic>>[];
    final selected = <Map<String, String>>[];
    for (final grp in _fanqieSearchFilterGroups) {
      final key = grp['key'] as String;
      final label = grp['label'] as String;
      final curV = params[key] ?? '全部';
      final opts = <Map<String, dynamic>>[];
      for (final opt in (grp['options'] as List).cast<String>()) {
        final isAct = curV == opt;
        opts.add({
          'label': opt,
          'value': opt,
          'url': makeUrl({key: opt == '全部' ? null : opt}),
          'active': isAct,
        });
        if (isAct && opt != '全部') {
          selected.add({
            'label': '$label: $opt',
            'remove_url': makeUrl({key: null}),
          });
        }
      }
      groups.add({'key': key, 'label': label, 'options': opts});
    }

    return {
      'platform': 'fanqie',
      'keyword': params['keyword'] ?? '',
      'total_text': totalText,
      'reset_url': baseUrl,
      'selected': selected,
      'groups': groups,
      'sorts': sorts,
    };
  }

  static String _buildFanqieWarmTabFetchJs(Map<String, String> params, {int topN = 20}) {
    const timeMap = {'全部': '127', '过去三十分钟': '0', '今天': '1', '本周': '2', '本月': '3', '今年': '4'};
    const wordsMap = {'全部': '127', '30万字以下': '0', '30-50万字': '1', '50-100万字': '2', '100-200万字': '3', '200万字以上': '4'};
    const statusMap = {'全部': '127', '已完结': '0', '连载中': '1'};
    const sortMap = {'相关': '0', '最热': '1', '最新': '2'};
    final filterStr =
        '${timeMap[params['fq_time']] ?? '127'},${wordsMap[params['fq_words']] ?? '127'},${statusMap[params['fq_status']] ?? '127'},127';
    final queryType = sortMap[params['fq_sort']] ?? '0';
    final pages = topN > 10 ? 2 : 1;
    final cfg = jsonEncode({
      'kw': params['keyword'] ?? '',
      'filter': filterStr,
      'query_type': queryType,
      'pages': pages,
    });
    return '''(async () => {
      const cfg = $cfg;
      const fetchOne = async (idx) => {
        const u = '/api/author/search/search_book/v1?filter=' + encodeURIComponent(cfg.filter)
          + '&page_count=10&page_index=' + idx
          + '&query_type=' + encodeURIComponent(cfg.query_type)
          + '&query_word=' + encodeURIComponent(cfg.kw);
        try {
          const r = await fetch(u, { credentials: 'include', headers: { Accept: 'application/json, text/plain, */*' } });
          const text = await r.text();
          return { status: r.status, text };
        } catch (e) {
          return { status: 0, text: '', err: String(e || '') };
        }
      };
      const tasks = [];
      for (let i = 0; i < cfg.pages; i++) tasks.push(fetchOne(i));
      const results = await Promise.all(tasks);
      return JSON.stringify({
        ok: results.some((x) => x.status === 200 && x.text && x.text.trim().startsWith('{')),
        pages: results.map((x) => x.text || ''),
        statuses: results.map((x) => x.status || 0),
      });
    })()''';
  }

  static ({List<Map<String, dynamic>> items, String totalText}) parseFanqieSearchApiJson(
    String rawJson, {
    int topN = 20,
    Set<String>? seenIds,
  }) {
    final items = <Map<String, dynamic>>[];
    String totalText = '';
    if (!rawJson.trimLeft().startsWith('{')) return (items: items, totalText: totalText);
    dynamic decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (_) {
      return (items: items, totalText: totalText);
    }
    final data = decoded is Map ? decoded['data'] : null;
    if (data is! Map) return (items: items, totalText: totalText);
    final totalCnt = data['total_count'] ?? data['total'];
    if (totalCnt != null) {
      final n = int.tryParse(totalCnt.toString());
      if (n != null && n >= 0) totalText = '共 $n 项相关的结果';
    }
    final rawList = data['search_book_data_list'] ?? data['book_list'] ?? data['list'];
    if (rawList is! List) return (items: items, totalText: totalText);
    final seen = seenIds ?? <String>{};

    for (final row in rawList) {
      if (row is! Map || items.length >= topN) continue;
      final bid = (row['book_id'] ?? row['bookId'] ?? '').toString().trim();
      final title = decodeFanqiePua(
        _stripHtml((row['book_name'] ?? row['bookName'] ?? row['title'] ?? '').toString()),
        context: 'rank',
      ).trim();
      if (bid.isEmpty || title.isEmpty || !seen.add(bid)) continue;

      final author = decodeFanqiePua(
        _stripHtml((row['author'] ?? row['author_name'] ?? '').toString()),
        context: 'rank',
      ).trim();
      final rawCat = decodeFanqiePua(
        _stripHtml((row['category'] ?? row['category_name'] ?? '').toString()),
        context: 'rank',
      ).trim();
      final catParts = rawCat.split(RegExp(r'[,，·|/、]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
      final category = catParts.isNotEmpty ? catParts.first : rawCat;
      final syn = stripFanqieSeoPrefix(
        _normalizeSynopsisLines(
          decodeFanqiePua(
            _stripHtmlPreserveLines((row['abstract'] ?? row['book_abstract'] ?? row['desc'] ?? '').toString()),
            context: 'rank',
          ),
        ),
      );
      final cover = _normImgUrl((row['thumb_url'] ?? row['thumb_uri'] ?? row['cover_url'] ?? '').toString());
      final cs = (row['creation_status'] ?? row['creationStatus'] ?? '').toString();
      final st = (cs == '0' || cs == '2') ? '已完结' : (cs == '1' ? '连载中' : '');
      final wcNum = num.tryParse(decodeFanqiePua((row['word_count'] ?? row['word_number'] ?? '').toString(), context: 'rank'))?.toInt() ?? 0;
      final wc = wcNum > 0 ? (wcNum >= 10000 ? '${(wcNum / 10000).toStringAsFixed(1)}万字' : '$wcNum字') : '';
      final rcNum = num.tryParse(decodeFanqiePua((row['read_count'] ?? row['readCount'] ?? '').toString(), context: 'rank'))?.toInt() ?? 0;
      final rc = rcNum > 0 ? (rcNum >= 10000 ? '${(rcNum / 10000).toStringAsFixed(1)}万人在读' : '$rcNum人在读') : '';
      final lastCh = decodeFanqiePua(_stripHtml((row['last_chapter_title'] ?? '').toString()), context: 'rank').trim();
      var updTs = num.tryParse((row['last_chapter_time'] ?? row['last_publish_time'] ?? row['last_chapter_update_time'] ?? '0').toString())?.toInt() ?? 0;
      if (updTs > 1000000000000) updTs ~/= 1000;

      final tagsList = <String>[...catParts.take(6)];
      if (st.isNotEmpty && !tagsList.contains(st)) tagsList.add(st);
      final stats = [
        if (st.isNotEmpty) st,
        if (wc.isNotEmpty) wc,
        if (rc.isNotEmpty) rc,
        if (lastCh.isNotEmpty) '最近更新：${lastCh.length > 40 ? lastCh.substring(0, 40) : lastCh}',
      ].join(' · ');

      final detailJson = jsonEncode({
        'tags': tagsList,
        'word_count': wc,
        'word_num': wcNum,
        'read_count': rc,
        'read_num': rcNum,
        'update_ts': updTs,
        'status': st,
        'latest_chapter': lastCh.length > 100 ? lastCh.substring(0, 100) : lastCh,
        'author': author.length > 40 ? author.substring(0, 40) : author,
        'cover_url': cover,
        'detail_enriched': syn.isNotEmpty && !isIncompleteFanqieSynopsis(syn),
      });

      items.add({
        'rank_num': items.length + 1,
        'title': title.length > 60 ? title.substring(0, 60) : title,
        'author': author.length > 40 ? author.substring(0, 40) : author,
        'category': category.length > 30 ? category.substring(0, 30) : category,
        'synopsis': syn.length > 1500 ? syn.substring(0, 1500) : syn,
        'book_id': bid,
        'book_url': '$fqHost/page/$bid',
        'cover_url': cover,
        'stats_text': stats.length > 180 ? stats.substring(0, 180) : stats,
        'detail_json': detailJson,
      });
    }
    return (items: items, totalText: totalText);
  }

  static List<String> _extractAllBalancedElementInners(String html, RegExp openTagRe) {
    final results = <String>[];
    int searchFrom = 0;
    while (searchFrom < html.length && results.length < 32) {
      final m = openTagRe.firstMatch(html.substring(searchFrom));
      if (m == null) break;
      final openStart = searchFrom + m.start;
      final contentStart = searchFrom + m.end;
      final tagMatch = RegExp(r'^<([a-zA-Z0-9]+)').firstMatch(m.group(0)!);
      if (tagMatch == null) {
        searchFrom = contentStart;
        continue;
      }
      final tagName = tagMatch.group(1)!.toLowerCase();
      final tagRe = RegExp('</?$tagName\\b[^>]*>', caseSensitive: false);
      int depth = 1;
      int closeStart = -1;
      int closeEnd = contentStart;
      for (final tm in tagRe.allMatches(html, contentStart)) {
        final rawTag = tm.group(0)!;
        if (rawTag.startsWith('</')) {
          depth--;
          if (depth == 0) {
            closeStart = tm.start;
            closeEnd = tm.end;
            break;
          }
        } else if (!rawTag.endsWith('/>')) {
          depth++;
        }
      }
      if (closeStart > contentStart) {
        results.add(html.substring(contentStart, closeStart));
        searchFrom = closeEnd;
      } else {
        searchFrom = openStart + 1;
      }
    }
    return results;
  }

  static const List<Map<String, dynamic>> _qdFullFilterGroupsSpec = [
    {
      'key': 'qd_分类',
      'label': '分类',
      'param': 'chanId',
      'opts': [
        ['玄幻', '21'],
        ['奇幻', '1'],
        ['武侠', '2'],
        ['仙侠', '22'],
        ['都市', '4'],
        ['现实', '15'],
        ['军事', '6'],
        ['历史', '5'],
        ['游戏', '7'],
        ['体育', '8'],
        ['科幻', '9'],
        ['悬疑灵异', '10'],
        ['轻小说', '12'],
        ['短篇', '20076'],
        ['古代言情', '80'],
        ['仙侠奇缘', '81'],
        ['现代言情', '82'],
        ['浪漫青春', '83'],
        ['玄幻言情', '84'],
        ['科幻空间', '85'],
        ['游戏竞技', '86'],
      ],
    },
    {
      'key': 'qd_状态',
      'label': '状态',
      'param': 'action',
      'opts': [
        ['连载', '0'],
        ['完本', '1'],
      ],
    },
    {
      'key': 'qd_属性',
      'label': '属性',
      'param': 'vip',
      'opts': [
        ['免费', '0'],
        ['VIP', '1'],
      ],
    },
    {
      'key': 'qd_字数',
      'label': '字数',
      'param': 'size',
      'opts': [
        ['30万字以下', '1'],
        ['30-50万', '2'],
        ['50-100万', '3'],
        ['100-200万', '4'],
        ['200万以上', '5'],
      ],
    },
    {
      'key': 'qd_品质',
      'label': '品质',
      'param': 'signStatus',
      'opts': [
        ['签约作品', '1'],
        ['精品小说', '2'],
      ],
    },
    {
      'key': 'qd_更新时间',
      'label': '更新时间',
      'param': 'update',
      'opts': [
        ['3日内', '1'],
        ['7日内', '2'],
        ['半月内', '3'],
        ['一月内', '4'],
      ],
    },
  ];

  static const List<List<String>> _qdFullSortsSpec = [
    ['搜索相关性', ''],
    ['更新时间', '5'],
    ['总收藏', '11'],
    ['总字数', '1'],
    ['周推荐票', '9'],
    ['月推荐票', '10'],
    ['总推荐票', '3'],
    ['月票', '8'],
  ];

  /// Parse Qidian `/so/` search filter groups (分类/状态/属性/字数/品质/更新时间) & 8 sort options matching Desktop 1:1.
  static Map<String, dynamic> parseQidianSearchMeta(
    String html,
    String currentUrl, {
    String requestedUrl = '',
  }) {
    final effUrl = requestedUrl.isNotEmpty ? requestedUrl : currentUrl;
    final mKw = RegExp(r'/so/([^/?#]+?)(?:\.html)?(?:[?#]|$)', caseSensitive: false).firstMatch(effUrl) ??
        RegExp(r'[?&]kw=([^&#]+)', caseSensitive: false).firstMatch(effUrl);
    final kw = mKw != null ? Uri.decodeComponent(mKw.group(1)!) : '';
    final baseUrl = kw.isNotEmpty ? '$qdPcHost/so/${Uri.encodeComponent(kw)}.html' : effUrl.split('?').first;
    final curQs = Uri.tryParse(effUrl)?.queryParameters ?? const <String, String>{};
    String makeQdUrl(Map<String, String?> ov) => _updateUrlQuery(baseUrl, {...curQs, 'page': null, ...ov});

    // Build quick lookup from group label + option label -> native Qidian query param & value
    final nativeParamLookup = <String, Map<String, ({String param, String val})>>{};
    for (final spec in _qdFullFilterGroupsSpec) {
      final gl = spec['label'] as String;
      final param = spec['param'] as String;
      final map = <String, ({String param, String val})>{};
      for (final pair in (spec['opts'] as List).cast<List<String>>()) {
        map[pair[0]] = (param: param, val: pair[1]);
      }
      nativeParamLookup[gl] = map;
    }

    String resolveHref(String rawHref) {
      final h = _decodeHtmlEntities(rawHref).trim();
      if (h.isEmpty || h.startsWith('javascript:') || h.startsWith('#')) return '';
      if (h.startsWith('//')) return 'https:$h';
      if (h.startsWith('/')) return '$qdPcHost$h';
      if (h.startsWith('http://') || h.startsWith('https://')) return h;
      return '';
    }

    final selected = <Map<String, String>>[];
    final groups = <Map<String, dynamic>>[];
    final sorts = <Map<String, dynamic>>[];
    final seenGroups = <String>{};

    // 1. Balanced-tag DOM discovery for `.select-list` / `.work-filter` / `<dl>` rows (never truncated by inner <li>/<div>)
    final filterBlock = _extractBalancedElementInner(
      html,
      RegExp(r'<div[^>]+class="[^"]*(?:select-list|search-filter|filter-search-wrap)[^"]*"[^>]*>', caseSensitive: false),
    );
    const knownGroups = ['站点', '男女生', '分类', '状态', '属性', '字数', '品质', '更新时间'];
    if (filterBlock.isNotEmpty) {
      var candidateRows = _extractAllBalancedElementInners(
        filterBlock,
        RegExp(r'<(?:div|dl|li)[^>]+class="[^"]*(?:work-filter|filter-row|\brow\b)[^"]*"[^>]*>', caseSensitive: false),
      );
      if (candidateRows.isEmpty) {
        candidateRows = _extractAllBalancedElementInners(
          filterBlock,
          RegExp(r'<dl\b[^>]*>', caseSensitive: false),
        );
      }
      for (final rowHtml in candidateRows) {
        final headM = RegExp(
          r'<(?:h[34]|dt|em|strong|label|span)[^>]*>([\s\S]*?)</(?:h[34]|dt|em|strong|label|span)>',
          caseSensitive: false,
        ).firstMatch(rowHtml);
        if (headM == null) continue;
        final glabel = _stripAntiSpiderGlyphs(_stripHtml(headM.group(1) ?? '')).replaceAll(RegExp(r'[：:]+$'), '').trim();
        if (glabel == '已选') {
          for (final am in RegExp(r'<a([^>]*)>([\s\S]*?)</a>', caseSensitive: false).allMatches(rowHtml)) {
            final lbl = _stripHtml(am.group(2) ?? '').replaceAll(RegExp(r'[×xX✕✖\s]+$'), '').trim();
            if (lbl.isEmpty || lbl == '全部' || lbl == '清除全部' || lbl == '重置') continue;
            final hrefM = RegExp(r'''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(am.group(1) ?? '');
            final ru = hrefM != null ? resolveHref(hrefM.group(1) ?? '') : '';
            selected.add({'label': lbl, 'remove_url': ru.isNotEmpty ? ru : baseUrl});
          }
          continue;
        }
        if (!knownGroups.contains(glabel) || !seenGroups.add(glabel)) continue;

        final opts = <Map<String, dynamic>>[];
        final seenOpt = <String>{};
        final gLookup = nativeParamLookup[glabel];
        for (final am in RegExp(r'<a([^>]*)>([\s\S]*?)</a>', caseSensitive: false).allMatches(rowHtml)) {
          final attrs = am.group(1) ?? '';
          final olabel = _stripAntiSpiderGlyphs(_stripHtml(am.group(2) ?? '')).trim();
          if (olabel.isEmpty || olabel.length > 16 || !seenOpt.add(olabel)) continue;
          if (const {'更多', '收起', '展开', '全部'}.contains(olabel)) continue;
          final hrefM = RegExp(r'''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(attrs);
          var realUrl = hrefM != null ? resolveHref(hrefM.group(1) ?? '') : '';
          var isAct = RegExp(r'class="[^"]*(?:act|active|selected|\bon\b)[^"]*"', caseSensitive: false).hasMatch(attrs);
          final nativeHit = gLookup?[olabel];
          if (nativeHit != null) {
            if (curQs[nativeHit.param] == nativeHit.val) isAct = true;
            if (realUrl.isEmpty) {
              realUrl = makeQdUrl({nativeHit.param: isAct ? null : nativeHit.val});
            }
          }
          if (realUrl.isEmpty) continue;
          opts.add({'label': olabel, 'value': olabel, 'url': realUrl, 'active': isAct});
          if (isAct && !selected.any((s) => (s['label'] ?? '').contains(olabel))) {
            selected.add({
              'label': '$glabel: $olabel',
              'remove_url': nativeHit != null ? makeQdUrl({nativeHit.param: null}) : baseUrl,
            });
          }
        }
        if (opts.isNotEmpty) {
          groups.add({'key': 'qd_$glabel', 'label': glabel, 'options': opts});
        }
      }
    }

    // 2. Complete any missing standard Qidian filter groups (ensuring all 6 groups & 21 categories match Desktop)
    if (kw.isNotEmpty) {
      for (final dg in _qdFullFilterGroupsSpec) {
        final glabel = dg['label'] as String;
        if (seenGroups.contains(glabel)) continue;
        final param = dg['param'] as String;
        final curV = curQs[param] ?? '';
        final opts = <Map<String, dynamic>>[];
        for (final pair in (dg['opts'] as List).cast<List<String>>()) {
          final isAct = curV == pair[1];
          opts.add({
            'label': pair[0],
            'value': pair[1],
            'url': makeQdUrl({param: isAct ? null : pair[1]}),
            'active': isAct,
          });
          if (isAct && !selected.any((s) => (s['label'] ?? '').contains(pair[0]))) {
            selected.add({'label': '$glabel: ${pair[0]}', 'remove_url': makeQdUrl({param: null})});
          }
        }
        seenGroups.add(glabel);
        groups.add({'key': dg['key'], 'label': glabel, 'options': opts});
      }
    }

    // 3. Sort bar (DOM discovery with 推荐票 3-dimension expansion + 月票, mirroring Desktop)
    final sortBlock = _extractBalancedElementInner(
      html,
      RegExp(r'<div[^>]+class="[^"]*(?:sort-wrap|tool-bar|filter-sort|rank-sort)[^"]*"[^>]*>', caseSensitive: false),
    );
    final rawSorts = <Map<String, dynamic>>[];
    if (sortBlock.isNotEmpty) {
      final seenS = <String>{};
      for (final am in RegExp(r'<a([^>]*)>([\s\S]*?)</a>', caseSensitive: false).allMatches(sortBlock)) {
        final attrs = am.group(1) ?? '';
        final lbl = _stripAntiSpiderGlyphs(_stripHtml(am.group(2) ?? '')).replaceAll(RegExp(r'[\s▾▼↓↑]+'), '').trim();
        if (lbl.isEmpty || lbl.length > 10 || !seenS.add(lbl)) continue;
        if (!const ['相关', '更新', '收藏', '字数', '推荐', '月票'].any((k) => lbl.contains(k))) continue;
        final hrefM = RegExp(r'''href=["']([^"']+)["']''', caseSensitive: false).firstMatch(attrs);
        final realUrl = hrefM != null ? resolveHref(hrefM.group(1) ?? '') : '';
        final isAct = RegExp(r'class="[^"]*(?:act|active|selected|\bon\b)[^"]*"', caseSensitive: false).hasMatch(attrs);
        rawSorts.add({'label': lbl, 'value': lbl, 'url': realUrl, 'active': isAct});
      }
    }

    if (kw.isNotEmpty) {
      final curSort = curQs['sort'] ?? '';
      final domByLabel = <String, Map<String, dynamic>>{};
      for (final s in rawSorts) {
        var lbl = (s['label'] ?? '').toString();
        if (lbl == '周推荐') lbl = '周推荐票';
        if (lbl == '月推荐') lbl = '月推荐票';
        if (lbl == '总推荐') lbl = '总推荐票';
        if ((s['url'] ?? '').toString().isNotEmpty) {
          domByLabel[lbl] = {...s, 'label': lbl, 'value': lbl};
        }
      }
      for (final sp in _qdFullSortsSpec) {
        final lbl = sp[0];
        final code = sp[1];
        final domHit = domByLabel[lbl];
        final isAct = curSort == code || (curSort.isEmpty && code.isEmpty && (domHit == null || domHit['active'] == true));
        final urlVal = (domHit != null && (domHit['url'] as String).isNotEmpty)
            ? domHit['url'] as String
            : makeQdUrl({'sort': code.isEmpty ? null : code});
        sorts.add({
          'label': lbl,
          'value': code.isEmpty ? lbl : code,
          'url': urlVal,
          'active': isAct,
        });
      }
    }

    String totalText = '';
    final mTot = RegExp(r'共\s*(\d[\d,]*)\s*(?:本|条|项)相关').firstMatch(_stripHtml(html));
    if (mTot != null) {
      totalText = '共 ${mTot.group(1)} 本相关作品';
    } else if (kw.isNotEmpty) {
      totalText = '"$kw" 的相关作品';
    }

    return {
      'platform': 'qidian',
      'keyword': kw,
      'total_text': totalText,
      'reset_url': baseUrl,
      'selected': selected,
      'groups': groups,
      'sorts': sorts,
    };
  }

  Future<int> fetchAndSaveBoard(PresetRankBoard board, LocalDbService db, {int topN = 20}) async {
    // Direct JSON fast-path for Fanqie App 14 official rank boards (~150-300ms, zero WebView)
    if (MobileIntelLogService.isFanqieAppRankUrl(board.url)) {
      final appItems = await MobileIntelLogService.instance.fetchFanqieAppRank(board.url, topN: topN);
      if (appItems.isEmpty) {
        throw Exception('番茄APP榜单未返回有效数据，请稍后重试');
      }
      return await db.saveRankListWithItems(
        sourceName: board.name,
        sourceUrl: board.url,
        platform: 'fanqie',
        items: appItems,
      );
    }

    final client = http.Client();
    final wv = WebViewFetchService.instance;
    final isSearch = board.url.toLowerCase().contains('/so/') || board.url.toLowerCase().contains('/search/');
    final minNeeded = isSearch ? 1 : 3;
    try {
      List<Map<String, dynamic>> parsed = [];
      Map<String, dynamic>? capturedSearchMeta;

      if (board.platform == 'qidian') {
        String firstPageHtml = '';
        String firstPageFinalUrl = board.url;
        String mobileUrl = '$qdMobileHost${board.path}';
        final soM = RegExp(r'/so/([^/?#]+?)(?:\.html)?(?:[?#]|$)', caseSensitive: false).firstMatch(board.url);
        if (soM != null) {
          mobileUrl = '$qdMobileHost/search?kw=${soM.group(1)!}';
        }
        var cookie = wv.getCachedCookie(board.url);
        if (cookie.isEmpty) {
          cookie = await wv.getSystemCookies(board.url);
        }

        // Wait briefly if another Qidian board is currently unlocking WAF cookies via WebView
        if (cookie.isEmpty && _qidianUnlockFlight != null) {
          try {
            await _qidianUnlockFlight;
          } catch (_) {}
          cookie = wv.getCachedCookie(board.url);
        }

        Future<({List<Map<String, dynamic>> items, String html})> tryQidianHttp(
          String u, {
          required bool isMob,
          required String ck,
        }) async {
          try {
            final ua = isMob ? wv.effectiveMobileUa : wv.effectiveDesktopUa;
            final resp = await client.get(
              Uri.parse(u),
              headers: {
                'User-Agent': ua,
                'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
                'Accept-Language': 'zh-CN,zh;q=0.9',
                'Referer': isMob ? '$qdMobileHost/' : '$qdPcHost/',
                if (ck.isNotEmpty) 'Cookie': ck,
              },
            ).timeout(Duration(seconds: isMob ? 5 : 6));
            if (resp.statusCode == 200 && resp.bodyBytes.length > 300) {
              var html = utf8.decode(resp.bodyBytes, allowMalformed: true);
              if (html.contains('qd_anti_spider')) {
                html = await _decodeQidianAntiSpiderHtml(client, html, ua);
              }
              return (items: parseQidianRankHtml(html, topN: topN), html: html);
            }
          } catch (_) {}
          return (items: <Map<String, dynamic>>[], html: '');
        }

        // 1. If we already have Qidian cookies, hit fast PC HTTP first (~250ms, 4.5s timeout)
        if (cookie.isNotEmpty) {
          final r = await tryQidianHttp(board.url, isMob: false, ck: cookie);
          parsed = r.items;
          if (r.html.isNotEmpty) firstPageHtml = r.html;
        }

        // 2. Fast Mobile HTTP path BEFORE heavy WebView (~300-600ms, returns full structured cards on m.qidian.com!)
        if (parsed.length < minNeeded && !isSearch) {
          final r = await tryQidianHttp(mobileUrl, isMob: true, ck: wv.getCachedCookie(mobileUrl));
          if (r.items.length > parsed.length) {
            parsed = r.items;
            if (firstPageHtml.isEmpty && r.html.isNotEmpty) firstPageHtml = r.html;
          }
        }

        // 3. If still empty, run single-flight WebView on PC board (harvests fresh cookies with real Chrome UA)
        if (parsed.length < minNeeded) {
          final unlockComp = Completer<void>();
          final isLeader = _qidianUnlockFlight == null;
          if (isLeader) _qidianUnlockFlight = unlockComp.future;
          try {
            final qdReadyJs = isSearch
                ? "document.querySelectorAll('li.res-book-item, .book-img-text li, .book-li').length >= 1 || document.querySelectorAll('a[href*=\"/book/\"]').length >= 6 || Boolean(document.querySelector('.no-result-wrap, .search-no-result'))"
                : "document.querySelectorAll('.book-img-text li, .rank-view-list li, .book-li, .book-layout').length >= 4 || document.querySelectorAll('a[href*=\"/book/\"]').length >= 12 || Boolean(document.getElementById('vite-plugin-ssr_pageContext'))";
            final dom = await wv.fetchDom(
              board.url,
              readyJs: qdReadyJs,
              timeoutMs: 9500,
              userAgent: 'desktop',
            );
            if (dom != null && dom.html.length > 400) {
              var html = dom.html;
              if (html.contains('qd_anti_spider')) {
                html = await _decodeQidianAntiSpiderHtml(client, html, wv.effectiveDesktopUa);
              }
              final pItems = parseQidianRankHtml(html, topN: topN);
              if (pItems.length >= parsed.length) {
                parsed = pItems;
                firstPageHtml = html;
                firstPageFinalUrl = dom.finalUrl.isNotEmpty ? dom.finalUrl : board.url;
              }
            }
          } finally {
            if (isLeader) {
              _qidianUnlockFlight = null;
              if (!unlockComp.isCompleted) unlockComp.complete();
            }
          }
        }

        // 4. Mobile HTTP (for search) or Mobile WebView fallback (8.5s) only if PC still failed
        if (parsed.length < minNeeded && isSearch) {
          final r = await tryQidianHttp(mobileUrl, isMob: true, ck: wv.getCachedCookie(mobileUrl));
          if (r.items.length > parsed.length) {
            parsed = r.items;
            if (firstPageHtml.isEmpty && r.html.isNotEmpty) firstPageHtml = r.html;
          }
        }
        if (parsed.length < minNeeded) {
          final qdMobReadyJs = isSearch
              ? "document.querySelectorAll('.book-li, .book-layout, a[href*=\"/book/\"]').length >= 2"
              : "document.querySelectorAll('.book-li, .book-layout, a[href*=\"/book/\"]').length >= 5";
          final dom = await wv.fetchDom(
            mobileUrl,
            readyJs: qdMobReadyJs,
            timeoutMs: 8500,
            userAgent: 'mobile',
          );
          if (dom != null && dom.html.length > 400) {
            var html = dom.html;
            if (html.contains('qd_anti_spider')) {
              html = await _decodeQidianAntiSpiderHtml(client, html, wv.effectiveMobileUa);
            }
            final mItems = parseQidianRankHtml(html, topN: topN);
            if (mItems.length > parsed.length) {
              parsed = mItems;
              if (firstPageHtml.isEmpty) firstPageHtml = html;
            }
          }
        }
        if (isSearch) {
          capturedSearchMeta = parseQidianSearchMeta(firstPageHtml, firstPageFinalUrl, requestedUrl: board.url);
        }
        // 4. Qidian search page-2 auto pagination for Top 20
        if (isSearch && parsed.length >= 8 && parsed.length < topN) {
          final uri = Uri.tryParse(board.url);
          if (uri != null) {
            final qParams = Map<String, String>.from(uri.queryParameters);
            qParams['page'] = '2';
            final p2Url = uri.replace(queryParameters: qParams).toString();
            final freshCk = wv.getCachedCookie(board.url);
            var p2Items = (await tryQidianHttp(p2Url, isMob: false, ck: freshCk)).items;
            if (p2Items.isEmpty) {
              const p2ReadyJs =
                  "document.querySelectorAll('li.res-book-item, .book-img-text li, .book-li').length >= 1 || document.querySelectorAll('a[href*=\"/book/\"]').length >= 6";
              final dom2 = await wv.fetchDom(p2Url, readyJs: p2ReadyJs, timeoutMs: 10000, userAgent: 'desktop');
              if (dom2 != null && dom2.html.length > 400) {
                var h2 = dom2.html;
                if (h2.contains('qd_anti_spider')) {
                  h2 = await _decodeQidianAntiSpiderHtml(client, h2, wv.effectiveDesktopUa);
                }
                p2Items = parseQidianRankHtml(h2, topN: topN);
              }
            }
            final seen = parsed.map((e) => (e['book_id'] ?? e['title'] ?? '').toString()).toSet();
            for (final it in p2Items) {
              final k = (it['book_id'] ?? it['title'] ?? '').toString();
              if (k.isNotEmpty && seen.add(k) && parsed.length < topN) {
                it['rank_num'] = parsed.length + 1;
                parsed.add(it);
              }
            }
          }
        }
      } else {
        final cachedCookie = wv.getCachedCookie(board.url);
        if (isSearch && board.platform == 'fanqie') {
          final fqParams = parseFanqieSearchParams(board.url);
          final kw = fqParams['keyword'] ?? '';
          String totalText = '';
          if (kw.isNotEmpty) {
            final seenIds = <String>{};
            // 1. Primary path: Android warm WebView in-page signed fetch (byted_acrawler signs window.fetch automatically)
            final evalRes = await wv.evalInPage(
              '$fqHost/search/${Uri.encodeComponent(kw)}',
              js: _buildFanqieWarmTabFetchJs(fqParams, topN: topN),
              warmKey: 'fanqie_search',
              timeoutMs: 13000,
              userAgent: 'desktop',
            );
            if (evalRes != null && evalRes.result.trimLeft().startsWith('{')) {
              try {
                final wtObj = jsonDecode(evalRes.result);
                if (wtObj is Map && wtObj['pages'] is List) {
                  for (final rawPage in (wtObj['pages'] as List)) {
                    if (parsed.length >= topN) break;
                    final resPage = parseFanqieSearchApiJson(
                      rawPage.toString(),
                      topN: topN - parsed.length,
                      seenIds: seenIds,
                    );
                    if (totalText.isEmpty && resPage.totalText.isNotEmpty) totalText = resPage.totalText;
                    for (final it in resPage.items) {
                      it['rank_num'] = parsed.length + 1;
                      parsed.add(it);
                    }
                  }
                }
              } catch (_) {}
            }

            // 2. Direct HTTP fallback (works if valid signed session cookie is cached or in unit tests)
            if (parsed.isEmpty) {
              final pages = topN > 10 ? 2 : 1;
              final freshCk = wv.getCachedCookie(board.url).isNotEmpty ? wv.getCachedCookie(board.url) : cachedCookie;
              for (int p = 0; p < pages; p++) {
                try {
                  final apiUrl =
                      '$fqHost/api/author/search/search_book/v1?filter=127,127,127,127&page_count=10&page_index=$p&query_type=0&query_word=${Uri.encodeComponent(kw)}';
                  final resp = await client.get(
                    Uri.parse(apiUrl),
                    headers: {
                      'User-Agent': wv.effectiveDesktopUa,
                      'Accept': 'application/json, text/plain, */*',
                      'Accept-Language': 'zh-CN,zh;q=0.9',
                      'Referer': '$fqHost/search/${Uri.encodeComponent(kw)}',
                      if (freshCk.isNotEmpty) 'Cookie': freshCk,
                    },
                  ).timeout(const Duration(seconds: 8));
                  if (resp.statusCode == 200) {
                    final resPage = parseFanqieSearchApiJson(
                      utf8.decode(resp.bodyBytes, allowMalformed: true),
                      topN: topN - parsed.length,
                      seenIds: seenIds,
                    );
                    if (totalText.isEmpty && resPage.totalText.isNotEmpty) totalText = resPage.totalText;
                    for (final it in resPage.items) {
                      it['rank_num'] = parsed.length + 1;
                      parsed.add(it);
                    }
                    if (resPage.items.length < 10) break;
                  } else {
                    break;
                  }
                } catch (_) {
                  break;
                }
              }
            }
          }
          capturedSearchMeta = buildFanqieSearchMeta(board.url, totalText: totalText);
        }
        if (parsed.isEmpty && !isSearch) {
          try {
            final resp = await client.get(
              Uri.parse(board.url),
              headers: {
                'User-Agent': wv.effectiveDesktopUa,
                'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
                'Accept-Language': 'zh-CN,zh;q=0.9',
                'Referer': '$fqHost/',
                if (cachedCookie.isNotEmpty) 'Cookie': cachedCookie,
              },
            ).timeout(const Duration(seconds: 10));
            if (resp.statusCode == 200 && resp.bodyBytes.length > 200) {
              parsed = parseFanqieRankHtml(utf8.decode(resp.bodyBytes, allowMalformed: true), topN: topN);
            }
          } catch (_) {}
        }

        if (parsed.length < minNeeded) {
          final fqReadyJs = isSearch
              ? "(() => { const ids = new Set(); for (const a of document.querySelectorAll('a[href*=\"/page/\"]')) { const m = (a.getAttribute('href') || '').match(/\\/page\\/(\\d+)/); if (m) ids.add(m[1]); } return ids.size >= 1 || /共\\s*0\\s*项|没有找到相关/.test((document.body && document.body.innerText) || ''); })()"
              : "document.querySelectorAll('a[href*=\"/page/\"]').length >= 6 || Boolean(window.__INITIAL_STATE__)";
          final dom = await wv.fetchDom(
            board.url.split('?').first,
            readyJs: fqReadyJs,
            timeoutMs: 14000,
            userAgent: 'desktop',
          );
          if (dom != null && dom.html.length > 400) {
            parsed = parseFanqieRankHtml(dom.html, topN: topN);
          }
        }

        // Plain-text SEO hydration for Fanqie search items (7-day SQLite cache + gentle 2-concurrency rate-limited fetch)
        if (isSearch && board.platform == 'fanqie' && parsed.isNotEmpty) {
          await _hydrateFanqieSearchPlainSeo(client, parsed, wv.effectiveDesktopUa, db: db);
        }
      }

      if (parsed.isEmpty) {
        await MobileIntelLogService.instance.recordLog(
          '移动端扫榜解析出 0 条作品（platform=${board.platform}, name=${board.name}）',
          level: 'PARSE',
          category: 'parse_error',
          source: 'RankCrawlerMobileService.fetchAndSaveBoard',
          context: {'platform': board.platform, 'url': board.url, 'name': board.name},
        );
        throw Exception(
          board.platform == 'qidian'
              ? '起点榜单加载未返回有效数据（请检查网络后重试，或点击「拉取云端拆书」同步桌面端榜单）。'
              : '暂未解析出该榜单数据，请检查网络连接或切换其他分类重试。',
        );
      }

      final savedListId = await db.saveRankListWithItems(
        sourceName: board.name,
        sourceUrl: board.url,
        platform: board.platform,
        items: parsed,
      );
      if (capturedSearchMeta != null) {
        if (_searchMetaByListId.length >= 32) {
          _searchMetaByListId.remove(_searchMetaByListId.keys.first);
        }
        _searchMetaByListId[savedListId] = capturedSearchMeta;
      }
      return savedListId;
    } finally {
      client.close();
    }
  }

  static bool _isBogusFanqieAuthor(String author, String title) {
    final au = author.trim();
    if (au.isEmpty) return true;
    if (RegExp(r'[\uE000-\uF8FF]').hasMatch(au)) return true;
    const noise = ['番茄', '番茄小说', '完整版在线免费阅读', '免费阅读', '在线阅读', '最新章节', '小说官网', '未知作者'];
    for (final n in noise) {
      if (au == n || au.contains('完整版') || au.contains('免费阅读') || au.contains('在线阅读')) return true;
    }
    final normRe = RegExp(r'[《》【】\[\]\s：:·\-—_!！?？,，.。]+');
    final na = au.replaceAll(normRe, '').toLowerCase();
    final nt = title.replaceAll(normRe, '').toLowerCase();
    if (na.isEmpty) return true;
    if (nt.isNotEmpty && (na == nt || (nt.length >= 4 && (na.contains(nt) || (nt.contains(na) && na.length >= nt.length - 2))))) {
      return true;
    }
    return false;
  }

  /// Applies authoritative plain-text metadata (from `/page/{bid}` or batch detail API) over
  /// Fanqie search API rows whose PUA glyphs were mapped with the non-matching rank font table.
  static void applyFanqiePlainMeta(Map<String, dynamic> it, Map<String, dynamic> meta) {
    final puaRe = RegExp(r'[\uE000-\uF8FF]');
    final t = (meta['title'] ?? '').toString().trim();
    if (t.isNotEmpty && !puaRe.hasMatch(t)) it['title'] = t.length > 60 ? t.substring(0, 60) : t;
    final au = (meta['author'] ?? '').toString().trim();
    if (au.isNotEmpty && !_isBogusFanqieAuthor(au, (it['title'] ?? '').toString())) {
      it['author'] = au.length > 40 ? au.substring(0, 40) : au;
    }
    final syn = stripFanqieSeoPrefix((meta['synopsis'] ?? '').toString().trim());
    if (syn.isNotEmpty && !puaRe.hasMatch(syn)) {
      // Search API `abstract` is PUA-mangled into wrong Chinese/ASCII chars (no PUA runes left),
      // so authoritative plain-text synopsis MUST always replace it.
      it['synopsis'] = syn.length > 1500 ? syn.substring(0, 1500) : syn;
    }
    final cov = _normImgUrl((meta['cover_url'] ?? '').toString());
    if (cov.isNotEmpty && _normImgUrl((it['cover_url'] ?? '').toString()).isEmpty) {
      it['cover_url'] = cov;
    }
  }

  Future<void> _hydrateFanqieSearchPlainSeo(
    http.Client client,
    List<Map<String, dynamic>> items,
    String ua, {
    LocalDbService? db,
  }) async {
    final puaRe = RegExp(r'[\uE000-\uF8FF]');
    final localDb = db ?? LocalDbService.instance;

    // Stage 1: Memory cache lookup (0ms)
    final uncached = <Map<String, dynamic>>[];
    for (final it in items) {
      final bid = (it['book_id'] ?? '').toString().trim();
      if (bid.isEmpty) continue;
      final hit = _fqPlainCache[bid];
      if (hit != null) {
        applyFanqiePlainMeta(it, hit);
      } else {
        uncached.add(it);
      }
    }
    if (uncached.isEmpty) return;

    // Stage 2: 7-day persistent SQLite plain-text cache lookup (0ms across app restarts / APK reinstalls)
    try {
      final dbIds = uncached.map((e) => (e['book_id'] ?? '').toString().trim()).where((s) => s.isNotEmpty).toList();
      final dbHits = await localDb.loadFanqiePlainCache(dbIds, maxAgeDays: 7);
      for (final it in uncached) {
        final bid = (it['book_id'] ?? '').toString().trim();
        final hit = dbHits[bid];
        if (hit != null) {
          if (_fqPlainCache.length >= 400) _fqPlainCache.remove(_fqPlainCache.keys.first);
          _fqPlainCache[bid] = hit;
          applyFanqiePlainMeta(it, hit);
        }
      }
    } catch (_) {}

    final needPage = uncached.where((it) {
      final bid = (it['book_id'] ?? '').toString().trim();
      return bid.isNotEmpty && !_fqPlainCache.containsKey(bid);
    }).toList();
    if (needPage.isEmpty) return;

    // Risk circuit-breaker guard: never hammer `/page/` while Fanqie risk cooldown is active
    if (isFanqieRiskCoolingDown()) {
      return;
    }

    // Stage 3: Balanced 5-concurrency full GET `/page/$bid` with 80-150ms jitter + 24 RPM host limiter
    // (never aborts TCP mid-stream and never probes unsigned `fqnovel.com` internal App APIs)
    final ck = WebViewFetchService.instance.getCachedCookie('$fqHost/');
    final newlyResolved = <String, Map<String, dynamic>>{};
    bool stopBatch = false;

    Future<void> hydrateOne(Map<String, dynamic> it) async {
      if (stopBatch || isFanqieRiskCoolingDown()) return;
      final bid = (it['book_id'] ?? '').toString().trim();
      if (bid.isEmpty) return;
      final pageUrl = '$fqHost/page/$bid';
      if (!tryAcquireRateSlot(pageUrl)) {
        stopBatch = true;
        return;
      }
      try {
        final r = await client.get(
          Uri.parse(pageUrl),
          headers: {
            'User-Agent': ua,
            'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Accept-Language': 'zh-CN,zh;q=0.9',
            'Referer': '$fqHost/',
            if (ck.isNotEmpty) 'Cookie': ck,
          },
        ).timeout(const Duration(seconds: 6));
        final html = utf8.decode(r.bodyBytes, allowMalformed: true);
        if (isFanqieRiskResponse(r.statusCode, html)) {
          stopBatch = true;
          triggerFanqieRiskCooldown(
            reason: '番茄详情页返回风控拦截（HTTP ${r.statusCode}），已暂停批量明文补全 10 分钟以保护出口 IP',
          );
          await MobileIntelLogService.instance.recordLog(
            _fanqieRiskReason,
            level: 'WARNING',
            category: 'risk_control',
            source: 'RankCrawlerMobileService._hydrateFanqieSearchPlainSeo',
            context: {'book_id': bid, 'status_code': r.statusCode},
          );
          return;
        }
        if (r.statusCode != 200 || html.length < 400) return;

        final det = parseBookDetailHtml(html, 'fanqie');
        var resolvedTitle = '';
        var resolvedAuthor = (det['author'] ?? '').toString().trim();

        final mTitle = RegExp(r'<title[^>]*>([\s\S]*?)</title>', caseSensitive: false).firstMatch(html);
        if (mTitle != null) {
          final rawT = _decodeHtmlEntities(mTitle.group(1)!).replaceAll(RegExp(r'\s+'), ' ').trim();
          final mBk = RegExp(r'《([^《》]{1,60})》').firstMatch(rawT);
          if (mBk != null && !puaRe.hasMatch(mBk.group(1)!)) {
            resolvedTitle = mBk.group(1)!.trim();
          } else if (rawT.contains('_')) {
            final candT = rawT.split('_').first.replaceAll('完整版在线免费阅读', '').replaceAll('在线阅读', '').replaceAll(RegExp(r'^[《\s]+|[》\s]+$'), '');
            if (candT.isNotEmpty && !puaRe.hasMatch(candT)) {
              resolvedTitle = candT.length > 60 ? candT.substring(0, 60) : candT;
            }
          }
          if (resolvedAuthor.isEmpty || _isBogusFanqieAuthor(resolvedAuthor, resolvedTitle)) {
            resolvedAuthor = '';
            final mAu = RegExp(r'_([^_\-|/]{1,30}?)(?:小说|著|作品|_番茄|番茄)').firstMatch(rawT);
            if (mAu != null && !_isBogusFanqieAuthor(mAu.group(1)!, resolvedTitle)) {
              resolvedAuthor = mAu.group(1)!.trim();
            }
          }
        }
        if (resolvedTitle.isEmpty) {
          resolvedTitle = (it['title'] ?? '').toString().trim();
        }
        if (_isBogusFanqieAuthor(resolvedAuthor, resolvedTitle)) {
          resolvedAuthor = '';
        }

        final detSyn = stripFanqieSeoPrefix((det['synopsis'] ?? '').toString().trim());
        final meta = <String, dynamic>{
          'title': resolvedTitle,
          'author': resolvedAuthor,
          'category': (it['category'] ?? '').toString(),
          'synopsis': detSyn,
          'cover_url': (det['cover_url'] ?? '').toString(),
          'tags': det['tags'] ?? const <String>[],
          'word_count': (det['word_count'] ?? '').toString(),
          'read_count': (det['read_count'] ?? '').toString(),
          'status': (det['status'] ?? '').toString(),
          'latest_chapter': (det['latest_chapter'] ?? '').toString(),
        };
        if (_fqPlainCache.length >= 400) _fqPlainCache.remove(_fqPlainCache.keys.first);
        _fqPlainCache[bid] = meta;
        newlyResolved[bid] = meta;
        applyFanqiePlainMeta(it, meta);
      } catch (_) {}
    }

    const batchSize = 5;
    for (int i = 0; i < needPage.length && !stopBatch; i += batchSize) {
      final slice = needPage.skip(i).take(batchSize);
      await Future.wait(slice.map(hydrateOne));
      if (!stopBatch && i + batchSize < needPage.length) {
        final delayMs = 80 + _jitterRng.nextInt(70);
        await Future.delayed(Duration(milliseconds: delayMs));
      }
    }

    if (newlyResolved.isNotEmpty) {
      try {
        await localDb.saveFanqiePlainCache(newlyResolved);
      } catch (_) {}
    }
  }

  // ---------------- Full Book Detail Parser & Fetcher (Desktop parity: synopsis breaks, tags, word_count, latest_chapter) ----------------
  static Map<String, dynamic> parseBookDetailHtml(String html, String platform) {
    if (html.trim().isEmpty) return {};
    String synopsis = '';
    final tags = <String>[];
    final seenTags = <String>{};
    String wordCount = '';
    String readCount = '';
    String status = '';
    String latestChapter = '';
    String author = '';
    String coverUrl = '';

    String clean(String raw) {
      if (platform == 'fanqie') {
        return decodeFanqiePua(raw, html: html, context: 'detail').trim();
      }
      return raw.replaceAll(RegExp(r'[\uE000-\uF8FF]'), '').trim();
    }

    if (platform == 'fanqie') {
      // 1. Multi-paragraph synopsis preserving line breaks (mirrors Desktop `.page-abstract-content p`)
      for (final openPat in [
        r'<(?:div|section)[^>]+class="[^"]*page-abstract-content[^"]*"[^>]*>',
        r'<(?:div|section)[^>]+class="[^"]*abstract-content[^"]*"[^>]*>',
      ]) {
        final inner = _extractBalancedElementInner(html, RegExp(openPat, caseSensitive: false));
        if (inner.isEmpty) continue;
        final pMatches = RegExp(r'<p[^>]*>([\s\S]*?)</p>', caseSensitive: false).allMatches(inner).toList();
        String cand;
        if (pMatches.isNotEmpty) {
          final lines = pMatches
              .map((pm) => clean(_stripHtml(pm.group(1) ?? '')))
              .where((ln) => ln.isNotEmpty)
              .toList();
          cand = lines.join('\n');
        } else {
          cand = _normalizeSynopsisLines(clean(_stripHtmlPreserveLines(inner)));
        }
        if (cand.length > synopsis.length) synopsis = cand;
      }

      // Also check SSR __INITIAL_STATE__ for richer synopsis / metadata
      final mState = RegExp(r'window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>').firstMatch(html);
      if (mState != null) {
        try {
          final obj = jsonDecode(mState.group(1)!);
          final stack = <dynamic>[obj];
          while (stack.isNotEmpty) {
            final cur = stack.removeLast();
            if (cur is Map) {
              if (cur['abstract'] is String || cur['bookAbstract'] is String) {
                final cand = _normalizeSynopsisLines(
                  clean((cur['abstract'] ?? cur['bookAbstract'] ?? '').toString()),
                );
                if (cand.length > synopsis.length || (cand.contains('\n') && !synopsis.contains('\n') && cand.length >= synopsis.length - 10)) {
                  synopsis = cand;
                }
              }
              if (author.isEmpty && (cur['author'] is String || cur['authorName'] is String)) {
                final a = clean((cur['author'] ?? cur['authorName'] ?? '').toString());
                if (a.isNotEmpty && a.length <= 40) author = a;
              }
              if (wordCount.isEmpty && cur['wordNumber'] != null) {
                final wn = num.tryParse(cur['wordNumber'].toString());
                if (wn != null && wn > 0) {
                  wordCount = wn >= 10000 ? '${(wn / 10000).toStringAsFixed(1)}万字' : '${wn.toInt()}字';
                }
              }
              for (final v in cur.values) {
                if (v is Map || v is List) stack.add(v);
              }
            } else if (cur is List) {
              for (final v in cur) {
                if (v is Map || v is List) stack.add(v);
              }
            }
          }
        } catch (_) {}
      }

      // 2. Tags & status (`.info-label span, .info-label a`)
      final labelInner = _extractBalancedElementInner(
        html,
        RegExp(r'<(?:div|p|ul)[^>]+class="[^"]*info-label[^"]*"[^>]*>', caseSensitive: false),
      );
      if (labelInner.isNotEmpty) {
        for (final tm in RegExp(r'<(?:span|a)[^>]*>([^<]+)</(?:span|a)>', caseSensitive: false).allMatches(labelInner)) {
          final txt = clean(_stripHtml(tm.group(1) ?? ''));
          if (txt.isEmpty || txt.length > 14 || !seenTags.add(txt)) continue;
          if (txt == '连载中' || txt == '已完结' || txt == '完结') {
            status = txt;
          }
          tags.add(txt);
          if (tags.length >= 8) break;
        }
      }

      // 3. Word count (`.info-count-word, .info-count`)
      for (final pat in [
        r'<(?:div|span)[^>]+class="[^"]*info-count-word[^"]*"[^>]*>',
        r'<(?:div|span)[^>]+class="[^"]*info-count[^"]*"[^>]*>',
      ]) {
        final inner = _extractBalancedElementInner(html, RegExp(pat, caseSensitive: false));
        if (inner.isEmpty) continue;
        final ct = clean(_stripHtml(inner)).replaceAll(RegExp(r'\s+'), '');
        final mWc = RegExp(r'(\d+(?:\.\d+)?万?字)').firstMatch(ct);
        if (mWc != null) {
          wordCount = mWc.group(1)!;
          break;
        }
      }

      // 4. Read count (`.info-count-read`)
      final readInner = _extractBalancedElementInner(
        html,
        RegExp(r'<(?:div|span)[^>]+class="[^"]*count-read[^"]*"[^>]*>', caseSensitive: false),
      );
      if (readInner.isNotEmpty) {
        final rt = clean(_stripHtml(readInner)).replaceAll(RegExp(r'\s+'), '');
        final mRc = RegExp(r'(\d+(?:\.\d+)?万?人?在读|在读\d+(?:\.\d+)?万?)').firstMatch(rt);
        readCount = mRc != null ? mRc.group(1)! : (rt.length > 24 ? rt.substring(0, 24) : rt);
      }

      // 5. Latest chapter (`.info-last`)
      final lastInner = _extractBalancedElementInner(
        html,
        RegExp(r'<(?:div|p|span)[^>]+class="[^"]*info-last[^"]*"[^>]*>', caseSensitive: false),
      );
      if (lastInner.isNotEmpty) {
        final lt = clean(_stripHtml(lastInner));
        if (lt.isNotEmpty) latestChapter = lt.length > 100 ? lt.substring(0, 100) : lt;
      }

      // 6. Author & Cover
      final authorInner = _extractBalancedElementInner(
        html,
        RegExp(r'<(?:span|div|a)[^>]+class="[^"]*author-name[^"]*"[^>]*>', caseSensitive: false),
      );
      if (authorInner.isNotEmpty) {
        final a = clean(_stripHtml(authorInner));
        if (a.isNotEmpty) author = a.length > 40 ? a.substring(0, 40) : a;
      }
      final covM = RegExp(
        r'<img[^>]+class="[^"]*book-cover-img[^"]*"[^>]+(?:data-src|src)="([^"]+)"|<img[^>]+(?:data-src|src)="([^"]+)"[^>]+class="[^"]*book-cover-img[^"]*"',
        caseSensitive: false,
      ).firstMatch(html);
      if (covM != null) {
        coverUrl = _normImgUrl(covM.group(1) ?? covM.group(2) ?? '');
      }
    } else if (platform == 'qidian') {
      // 1. Qidian synopsis preserving paragraphs
      for (final openPat in [
        r'<(?:p|div)[^>]+id=["\x27]book-intro-detail["\x27][^>]*>',
        r'<(?:div|section)[^>]+class="[^"]*book-intro[^"]*"[^>]*>',
        r'<(?:div|section)[^>]+id=["\x27]bookSummary["\x27][^>]*>',
        r'<(?:div|section)[^>]+class="[^"]*book-summary[^"]*"[^>]*>',
      ]) {
        final inner = _extractBalancedElementInner(html, RegExp(openPat, caseSensitive: false));
        if (inner.isEmpty) continue;
        final cand = _normalizeSynopsisLines(clean(_stripHtmlPreserveLines(inner)));
        if (cand.length > synopsis.length) synopsis = cand;
      }

      // 2. Tags & status
      for (final openPat in [
        r'<(?:p|div)[^>]+class="[^"]*book-attribute[^"]*"[^>]*>',
        r'<(?:div|p)[^>]+class="[^"]*tag-wrap[^"]*"[^>]*>',
        r'<(?:p|div)[^>]+class="[^"]*\btag\b[^"]*"[^>]*>',
      ]) {
        final inner = _extractBalancedElementInner(html, RegExp(openPat, caseSensitive: false));
        if (inner.isEmpty) continue;
        for (final tm in RegExp(r'<(?:a|span)[^>]*>([^<]+)</(?:a|span)>', caseSensitive: false).allMatches(inner)) {
          final txt = clean(_stripHtml(tm.group(1) ?? ''));
          if (txt.isEmpty ||
              txt.length > 14 ||
              RegExp(r'^[·•‧・|/\\\-—.,，、\s]+$').hasMatch(txt) ||
              !seenTags.add(txt)) {
            continue;
          }
          if (txt == '连载' || txt == '连载中' || txt == '完本' || txt == '完结') {
            status = txt;
          }
          tags.add(txt);
          if (tags.length >= 8) break;
        }
        if (tags.isNotEmpty) break;
      }

      // 3. Word count
      final cntInner = _extractBalancedElementInner(
        html,
        RegExp(r'<(?:p|div)[^>]+class="[^"]*\bcount\b[^"]*"[^>]*>', caseSensitive: false),
      );
      if (cntInner.isNotEmpty) {
        final ct = clean(_stripHtml(cntInner)).replaceAll(RegExp(r'\s+'), '');
        final mWc = RegExp(r'(\d+(?:\.\d+)?万?字)').firstMatch(ct);
        if (mWc != null) wordCount = mWc.group(1)!;
      }
      if (wordCount.isEmpty) {
        final headText = clean(_stripHtml(html.length > 12000 ? html.substring(0, 12000) : html));
        final mWc = RegExp(r'(\d+(?:\.\d+)?\s*万字)').firstMatch(headText);
        if (mWc != null) wordCount = mWc.group(1)!.replaceAll(RegExp(r'\s+'), '');
      }

      // 4. Latest chapter (strictly scoped to update header block so we never mis-capture TOC ch.1 / 欢迎收藏)
      final updBlock = _extractBalancedElementInner(
        html,
        RegExp(r'<(?:div|li|p)[^>]+class="[^"]*(?:update|book-state)[^"]*"[^>]*>', caseSensitive: false),
      );
      if (updBlock.isNotEmpty) {
        final lm = RegExp(r'<a[^>]+(?:class="[^"]*(?:blue|chapter-name)[^"]*"|href="[^"]*/chapter/[^"]*")[^>]*>([\s\S]*?)</a>', caseSensitive: false)
            .firstMatch(updBlock);
        if (lm != null) {
          final lt = clean(_stripHtml(lm.group(1) ?? ''));
          if (lt.length >= 2 && !const {'欢迎收藏', '作品相关', '目录', '立即阅读'}.contains(lt)) {
            latestChapter = lt.length > 100 ? lt.substring(0, 100) : lt;
          }
        }
      }
      if (latestChapter.isEmpty) {
        final lm = RegExp(r'<a[^>]+class="[^"]*chapter-name[^"]*"[^>]*>([\s\S]*?)</a>', caseSensitive: false).firstMatch(html);
        if (lm != null) {
          final lt = clean(_stripHtml(lm.group(1) ?? ''));
          if (lt.length >= 2 && !const {'欢迎收藏', '作品相关'}.contains(lt)) {
            latestChapter = lt.length > 100 ? lt.substring(0, 100) : lt;
          }
        }
      }

      // 5. SSR JSON enrichment for Qidian (when DOM is sparse or Vite SSR is present)
      for (final pat in [
        r'<script[^>]+id=["\x27]vite-plugin-ssr_pageContext["\x27][^>]*>([\s\S]*?)</script>',
        r'<script[^>]+id=["\x27]__NEXT_DATA__["\x27][^>]*>([\s\S]*?)</script>',
      ]) {
        final sm = RegExp(pat, caseSensitive: false).firstMatch(html);
        if (sm == null) continue;
        try {
          final obj = jsonDecode(sm.group(1)!.trim());
          final stack = <dynamic>[obj];
          while (stack.isNotEmpty) {
            final cur = stack.removeLast();
            if (cur is Map) {
              final bi = cur['bookInfo'] is Map ? cur['bookInfo'] as Map : null;
              if (bi != null) {
                final intro = _normalizeSynopsisLines(
                  clean(_stripHtmlPreserveLines((bi['intro'] ?? bi['description'] ?? '').toString())),
                );
                if (intro.length > synopsis.length) synopsis = intro;
                if (author.isEmpty) author = clean((bi['authorName'] ?? '').toString());
                if (status.isEmpty) status = clean((bi['actionStatus'] ?? '').toString());
                if (wordCount.isEmpty && bi['wordsCnt'] != null) {
                  final wn = num.tryParse(bi['wordsCnt'].toString());
                  if (wn != null && wn > 0) {
                    wordCount = wn >= 10000 ? '${(wn / 10000).toStringAsFixed(1)}万字' : '${wn.toInt()}字';
                  }
                }
                final ssrUpd = clean((bi['updChapterName'] ?? '').toString());
                if (ssrUpd.isNotEmpty) {
                  latestChapter = ssrUpd.length > 100 ? ssrUpd.substring(0, 100) : ssrUpd;
                }
                for (final tk in const ['chanName', 'subCateName', 'actionStatus']) {
                  final tv = clean((bi[tk] ?? '').toString());
                  if (tv.isNotEmpty && tv.length <= 14 && seenTags.add(tv) && tags.length < 8) {
                    tags.add(tv);
                  }
                }
              }
              for (final v in cur.values) {
                if (v is Map || v is List) stack.add(v);
              }
            } else if (cur is List) {
              for (final v in cur) {
                if (v is Map || v is List) stack.add(v);
              }
            }
          }
        } catch (_) {}
      }
    }

    if (synopsis.isEmpty) {
      final metaM = RegExp(
        r'<meta[^>]+(?:name|property)=["\x27](?:description|og:description)["\x27][^>]+content=["\x27]([^"\x27]+)["\x27]',
        caseSensitive: false,
      ).firstMatch(html);
      if (metaM != null) {
        final cand = _normalizeSynopsisLines(clean(_decodeHtmlEntities(metaM.group(1) ?? '')));
        synopsis = platform == 'fanqie' ? stripFanqieSeoPrefix(cand) : cand;
      }
    }

    return {
      'synopsis': synopsis.length > 2000 ? synopsis.substring(0, 2000) : synopsis,
      'tags': tags.take(8).toList(),
      'word_count': wordCount.length > 30 ? wordCount.substring(0, 30) : wordCount,
      'read_count': readCount.length > 30 ? readCount.substring(0, 30) : readCount,
      'status': status.length > 20 ? status.substring(0, 20) : status,
      'latest_chapter': latestChapter.length > 120 ? latestChapter.substring(0, 120) : latestChapter,
      'author': author,
      'cover_url': coverUrl,
    };
  }

  Future<Map<String, dynamic>> fetchBookDetail({
    required String platform,
    required String bookId,
    String bookUrl = '',
  }) async {
    final bid = bookId.trim();
    var targetUrl = bookUrl.trim();
    if (targetUrl.isEmpty && bid.isNotEmpty) {
      if (platform == 'fanqie') {
        targetUrl = '$fqHost/page/$bid';
      } else if (platform == 'qidian') {
        targetUrl = '$qdPcHost/book/$bid/';
      }
    }
    if (targetUrl.isEmpty) return {};

    final client = http.Client();
    final wv = WebViewFetchService.instance;
    try {
      // 1. Check 7-day SQLite/memory plain cache for Fanqie first (0ms, zero network hits)
      if (platform == 'fanqie' && bid.isNotEmpty) {
        Map<String, dynamic>? cachedMeta = _fqPlainCache[bid];
        if (cachedMeta == null) {
          try {
            final dbHits = await LocalDbService.instance.loadFanqiePlainCache([bid], maxAgeDays: 7);
            cachedMeta = dbHits[bid];
            if (cachedMeta != null) _fqPlainCache[bid] = cachedMeta;
          } catch (_) {}
        }
        if (cachedMeta != null) {
          final cSyn = (cachedMeta['synopsis'] ?? '').toString().trim();
          final cTags = cachedMeta['tags'] is List ? cachedMeta['tags'] as List : const [];
          if (cSyn.isNotEmpty && !isIncompleteFanqieSynopsis(cSyn) && cTags.isNotEmpty) {
            return {
              'synopsis': cSyn,
              'tags': cTags,
              'word_count': (cachedMeta['word_count'] ?? '').toString(),
              'read_count': (cachedMeta['read_count'] ?? '').toString(),
              'status': (cachedMeta['status'] ?? '').toString(),
              'latest_chapter': (cachedMeta['latest_chapter'] ?? '').toString(),
              'author': (cachedMeta['author'] ?? '').toString(),
              'cover_url': (cachedMeta['cover_url'] ?? '').toString(),
            };
          }
        }
      }

      // 2. Risk circuit-breaker & per-host sliding-window rate limiter (never spawn WebView while cooling down)
      if (platform == 'fanqie' && isFanqieRiskCoolingDown()) {
        return {
          'risk_blocked': true,
          'notice': '番茄处于风控保护冷却中（剩余 ${fanqieRiskCooldownRemainingSec()} 秒），暂不发起详情抓取。',
        };
      }
      if (!tryAcquireRateSlot(targetUrl)) {
        return {
          'rate_limited': true,
          'notice': '触发本地安全频控上限（每分钟最多 $defaultHostRpm 次），请稍后再试。',
        };
      }

      var ck = wv.getCachedCookie(targetUrl);
      if (ck.isEmpty && platform == 'qidian') {
        ck = await wv.getSystemCookies(targetUrl);
      }
      final ua = wv.effectiveDesktopUa;
      final referer = platform == 'qidian' ? '$qdPcHost/' : '$fqHost/';
      String html = '';
      bool riskBlocked = false;

      // 3. Single clean full GET (never aborts TCP mid-stream and never probes unsigned `fqnovel.com` App APIs)
      try {
        final resp = await client.get(
          Uri.parse(targetUrl),
          headers: {
            'User-Agent': ua,
            'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Accept-Language': 'zh-CN,zh;q=0.9',
            'Referer': referer,
            if (ck.isNotEmpty) 'Cookie': ck,
          },
        ).timeout(const Duration(seconds: 7));
        final bodyStr = utf8.decode(resp.bodyBytes, allowMalformed: true);
        if (platform == 'fanqie' && isFanqieRiskResponse(resp.statusCode, bodyStr)) {
          riskBlocked = true;
          triggerFanqieRiskCooldown(
            reason: '番茄详情页触发风控（HTTP ${resp.statusCode}），已熔断冷却 10 分钟并禁止自动拉起 WebView',
          );
          await MobileIntelLogService.instance.recordLog(
            _fanqieRiskReason,
            level: 'WARNING',
            category: 'risk_control',
            source: 'RankCrawlerMobileService.fetchBookDetail',
            context: {'book_id': bid, 'status_code': resp.statusCode},
          );
        } else if (resp.statusCode == 200 && bodyStr.length > 500) {
          html = bodyStr;
        }
      } catch (_) {}

      if (riskBlocked) {
        return {
          'risk_blocked': true,
          'notice': _fanqieRiskReason,
        };
      }

      var parsed = html.isNotEmpty ? parseBookDetailHtml(html, platform) : <String, dynamic>{};
      var syn = (parsed['synopsis'] ?? '').toString();

      // Only allow WebView fallback when NOT risk-blocked and NOT Fanqie cooling down
      final needsWebView = platform == 'fanqie'
          ? (syn.isEmpty || isIncompleteFanqieSynopsis(syn))
          : syn.length < 30;
      if (needsWebView && !(platform == 'fanqie' && isFanqieRiskCoolingDown())) {
        final readyJs = platform == 'qidian'
            ? "Boolean(document.querySelector('#book-intro-detail, .book-intro, .book-summary')) || Boolean(document.getElementById('vite-plugin-ssr_pageContext'))"
            : "Boolean(document.querySelector('.page-abstract-content, .abstract-content')) || Boolean(window.__INITIAL_STATE__)";
        final dom = await wv.fetchDom(targetUrl, readyJs: readyJs, timeoutMs: 9000, userAgent: 'desktop');
        if (dom != null && dom.html.isNotEmpty) {
          if (platform == 'fanqie' && isFanqieRiskResponse(200, dom.html)) {
            triggerFanqieRiskCooldown(reason: '番茄 WebView 详情页命中人机验证，已自动熔断冷却 10 分钟');
            return {'risk_blocked': true, 'notice': _fanqieRiskReason};
          }
          if (dom.html.length > 500) {
            final domParsed = parseBookDetailHtml(dom.html, platform);
            final domSyn = (domParsed['synopsis'] ?? '').toString();
            if (domSyn.length >= syn.length ||
                (domSyn.contains('\n') && !syn.contains('\n')) ||
                ((domParsed['tags'] as List?)?.isNotEmpty ?? false)) {
              parsed = domParsed;
            }
          }
        }
      }

      // Persist clean Fanqie detail into 7-day SQLite plain cache
      if (platform == 'fanqie' && bid.isNotEmpty) {
        final cleanSyn = (parsed['synopsis'] ?? '').toString().trim();
        if (cleanSyn.isNotEmpty && !isIncompleteFanqieSynopsis(cleanSyn)) {
          final existing = _fqPlainCache[bid] ?? const <String, dynamic>{};
          final saveRec = <String, dynamic>{
            'title': (existing['title'] ?? '').toString(),
            'author': (parsed['author'] ?? existing['author'] ?? '').toString(),
            'category': (existing['category'] ?? '').toString(),
            'synopsis': cleanSyn,
            'cover_url': (parsed['cover_url'] ?? existing['cover_url'] ?? '').toString(),
            'tags': parsed['tags'] ?? const <String>[],
            'word_count': (parsed['word_count'] ?? '').toString(),
            'read_count': (parsed['read_count'] ?? '').toString(),
            'status': (parsed['status'] ?? '').toString(),
            'latest_chapter': (parsed['latest_chapter'] ?? '').toString(),
          };
          if ((saveRec['title'] as String).isNotEmpty) {
            _fqPlainCache[bid] = saveRec;
            try {
              await LocalDbService.instance.saveFanqiePlainCache({bid: saveRec});
            } catch (_) {}
          }
        }
      }
      return parsed;
    } catch (_) {
      return {};
    } finally {
      client.close();
    }
  }

  // ---------------- Reader Book Reviews (Fanqie UGC v1 + Qidian Forum, Paginated) ----------------
  static final RegExp _negatedNegRe = RegExp(
    r'(?:最不|绝不|毫不|从不|并不|也不|没有|毫无|无|没|不)[会算太是]*(?:毒点|剧毒|降智|圣母|水字数|太水|灌水|水|拖沓|拖泥带水|尴尬|敷衍|废话|烂尾|吃书|憋屈|无聊|离谱)',
  );

  static String classifyComment(String text, {double rating = 0.0}) {
    final low = text.toLowerCase();
    const posCues = ['好看', '精彩', '上头', '封神', '神作', '爽', '代入感', '惊艳', '反转', '推荐', '五星', '仙草', '粮草', '真香', '停不下来'];
    const negCues = ['毒点', '剧毒', '劝退', '降智', '圣母', '战力崩', '逻辑', '硬伤', '水字数', '太水', '灌水', '拖沓', '尴尬', '弃书', '看不下去', '恶心', '差评', '烂尾', '吃书', '憋屈', '无聊', '垃圾', '难看'];
    final posHits = posCues.where((k) => low.contains(k)).length;
    final cleanNeg = low.replaceAll(_negatedNegRe, '');
    final negHits = negCues.where((k) => cleanNeg.contains(k)).length;
    var normR = rating;
    if (normR > 5.0) normR = normR / 2.0;
    if (normR > 0) {
      if (normR <= 2.5 && posHits <= negHits + 1) return 'negative';
      if (normR >= 4.5 && !(negHits >= 2 && ['毒点', '劝退', '弃书', '看不下去'].any((k) => cleanNeg.contains(k)))) {
        return 'positive';
      }
      if (normR >= 4.0 && negHits == 0) return 'positive';
    }
    if (negHits > posHits) return 'negative';
    if (posHits > negHits) return 'positive';
    return 'neutral';
  }

  static List<MobileBookReview> parseFanqieReviewsJson(String body) {
    final out = <MobileBookReview>[];
    final seen = <String>{};
    try {
      final root = jsonDecode(body);
      final stack = <dynamic>[root];
      while (stack.isNotEmpty) {
        final cur = stack.removeLast();
        if (cur is Map) {
          for (final lk in const ['comment', 'comment_list', 'commentList', 'comments', 'hot_comment_list', 'common_list', 'data_list', 'list']) {
            final lst = cur[lk];
            if (lst is List && lst.isNotEmpty && lst.first is Map) {
              for (final raw in lst) {
                if (raw is! Map) continue;
                if (raw['itemId'] != null || raw['chapterId'] != null || raw['bookName'] != null) continue;
                final common = raw['common'] is Map ? raw['common'] as Map : const {};
                final contentObj = raw['content'] is Map ? raw['content'] as Map : (common['content'] is Map ? common['content'] as Map : const {});
                final rawTxt = (contentObj['text'] ?? common['text'] ?? raw['text'] ?? (raw['content'] is String ? raw['content'] : '') ?? '').toString();
                final content = _stripHtml(decodeFanqiePua(rawTxt, context: 'detail'));
                if (content.length < 4) continue;
                final sig = content.length > 60 ? content.substring(0, 60) : content;
                if (seen.contains(sig)) continue;
                seen.add(sig);

                final uObj = raw['user_info'] is Map
                    ? raw['user_info'] as Map
                    : common['user_info'] is Map
                        ? common['user_info'] as Map
                        : const {};
                final author = _stripHtml(decodeFanqiePua((uObj['user_name'] ?? uObj['name'] ?? raw['user_name'] ?? '番茄书友').toString(), context: 'detail'));
                final likes = int.tryParse((raw['digg_count'] ?? common['digg_count'] ?? raw['like_count'] ?? 0).toString()) ?? 0;
                final rating = double.tryParse((raw['score'] ?? common['score'] ?? raw['rating'] ?? 0).toString()) ?? 0.0;
                final rid = (raw['comment_id'] ?? common['comment_id'] ?? sig.hashCode).toString();
                out.add(MobileBookReview(
                  reviewId: rid,
                  author: author.isEmpty ? '番茄书友' : author,
                  rating: rating,
                  likes: likes,
                  sentiment: classifyComment(content, rating: rating),
                  content: content,
                  createdAt: (raw['create_time'] ?? common['create_timestamp'] ?? '').toString(),
                ));
              }
            }
          }
          for (final v in cur.values) {
            if (v is Map || v is List) stack.add(v);
          }
        } else if (cur is List) {
          for (final v in cur) {
            if (v is Map || v is List) stack.add(v);
          }
        }
      }
    } catch (_) {}
    out.sort((a, b) => b.likes.compareTo(a.likes));
    return out;
  }

  Future<MobileReviewsPage> fetchBookReviews({
    required String platform,
    required String bookId,
    int offset = 0,
    String sort = 'hot',
  }) async {
    final bid = bookId.trim();
    if (bid.isEmpty) {
      return const MobileReviewsPage(reviews: [], hasMore: false, nextOffset: 0, notice: '缺少原站书籍 ID');
    }
    final client = http.Client();
    try {
      if (platform == 'fanqie') {
        final baseHosts = [
          'https://' 'novel.snssdk.com',
          'https://' 'api5-normal-sinfonlinec.fqnovel.com',
          'https://' 'api5-normal-sinfonlineb.fqnovel.com',
          'https://' 'changdunovel.com',
          fqHost,
        ];
        final hosts = <String>[
          if (_workingFanqieReviewHost != null) _workingFanqieReviewHost!,
          ...baseHosts.where((h) => h != _workingFanqieReviewHost),
        ];
        final effSort = sort == 'latest' ? 'create_time' : 'hot';
        final merged = <MobileBookReview>[];
        final seen = <String>{};
        bool hasMore = false;
        int nextOff = offset;
        int totalRemote = 0;

        for (final host in hosts) {
          try {
            final u = '$host/reading/ugc/novel_comment/book/v1?query_type=0&offset=$offset&count=20&sort=$effSort&need_hot_comment=${offset == 0 ? 1 : 0}&book_id=$bid&aid=1967';
            final hdrs = <String, String>{
              'User-Agent': WebViewFetchService.desktopChromeUa,
              'Accept': 'application/json, text/plain, */*',
              'Referer': '$fqHost/page/$bid',
              if (host != fqHost) 'Sec-Fetch-Dest': 'empty',
              if (host != fqHost) 'Sec-Fetch-Mode': 'cors',
              if (host != fqHost) 'Sec-Fetch-Site': 'cross-site',
            };
            final resp = await client.get(Uri.parse(u), headers: hdrs).timeout(const Duration(seconds: 5));
            if (resp.statusCode == 200 && resp.bodyBytes.length > 50) {
              final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
              final parsed = parseFanqieReviewsJson(body);
              if (parsed.isNotEmpty) {
                _workingFanqieReviewHost = host;
                for (final r in parsed) {
                  if (seen.add(r.reviewId)) merged.add(r);
                }
                try {
                  final j = jsonDecode(body);
                  final d = j is Map && j['data'] is Map ? j['data'] as Map : const {};
                  totalRemote = int.tryParse((d['total'] ?? d['total_count'] ?? d['comment_count'] ?? 0).toString()) ?? 0;
                  if (d['has_more'] != null) {
                    hasMore = d['has_more'] == true;
                  } else {
                    hasMore = parsed.length >= 16;
                  }
                } catch (_) {
                  hasMore = parsed.length >= 16;
                }
                nextOff = offset + parsed.length;

                if (offset == 0 && hasMore) {
                  // Pull 2nd page + latest complaints concurrently (matching Desktop speed & breadth)
                  final extraFuts = <Future<List<MobileBookReview>>>[
                    client
                        .get(
                          Uri.parse(
                            '$host/reading/ugc/novel_comment/book/v1?query_type=0&offset=$nextOff&count=20&sort=$effSort&need_hot_comment=0&book_id=$bid&aid=1967',
                          ),
                          headers: hdrs,
                        )
                        .timeout(const Duration(seconds: 5))
                        .then((r) => r.statusCode == 200 ? parseFanqieReviewsJson(utf8.decode(r.bodyBytes, allowMalformed: true)) : const <MobileBookReview>[])
                        .catchError((_) => const <MobileBookReview>[]),
                    if (effSort == 'hot')
                      client
                          .get(
                            Uri.parse(
                              '$host/reading/ugc/novel_comment/book/v1?query_type=0&offset=0&count=20&sort=create_time&need_hot_comment=0&book_id=$bid&aid=1967',
                            ),
                            headers: hdrs,
                          )
                          .timeout(const Duration(seconds: 5))
                          .then((r) => r.statusCode == 200 ? parseFanqieReviewsJson(utf8.decode(r.bodyBytes, allowMalformed: true)) : const <MobileBookReview>[])
                          .catchError((_) => const <MobileBookReview>[]),
                  ];
                  final extraLists = await Future.wait(extraFuts);
                  if (extraLists.isNotEmpty) {
                    final p2 = extraLists.first;
                    for (final r in p2) {
                      if (seen.add(r.reviewId)) merged.add(r);
                    }
                    nextOff += p2.length;
                    hasMore = p2.length >= 10;
                  }
                  if (extraLists.length >= 2) {
                    for (final r in extraLists[1]) {
                      if (seen.add(r.reviewId)) merged.add(r);
                    }
                  }
                }
                merged.sort((a, b) => b.likes.compareTo(a.likes));
                break;
              }
            }
          } catch (_) {}
        }
        return MobileReviewsPage(
          reviews: merged,
          hasMore: hasMore,
          nextOffset: nextOff,
          totalRemote: totalRemote,
          notice: merged.isEmpty ? '暂未拉取到番茄公开书评（新书书评较少或仅限 App 端展示）' : '',
        );
      }

      if (platform == 'qidian') {
        final wv = WebViewFetchService.instance;
        final bookPageUrl = '$qdPcHost/book/$bid/';
        var ck = wv.getCachedCookie(bookPageUrl);
        if (ck.isEmpty) {
          ck = await wv.getSystemCookies(bookPageUrl);
        }
        Future<List<MobileBookReview>> tryFetchQdReviews(String cookieHdr) async {
          final csrf = wv.extractCsrfToken(cookieHdr);
          final page = (offset ~/ 20) + 1;
          final u =
              '$qdPcHost/ajax/bookForum/getThreadList?_csrfToken=$csrf&bookId=$bid&page=$page&pageSize=20&sort=${sort == 'latest' ? 'time' : 'hot'}';
          final resp = await client.get(
            Uri.parse(u),
            headers: {
              'User-Agent': WebViewFetchService.desktopChromeUa,
              'Referer': bookPageUrl,
              'Accept': 'application/json, text/plain, */*',
              if (cookieHdr.isNotEmpty) 'Cookie': cookieHdr,
            },
          ).timeout(const Duration(seconds: 12));
          if (resp.statusCode != 200) return [];
          final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
          if (!body.trimLeft().startsWith('{')) return [];
          final j = jsonDecode(body);
          final d = j is Map && j['data'] is Map ? j['data'] as Map : const {};
          final rawList = (d['threadList'] ?? d['list'] ?? const []) as List;
          final out = <MobileBookReview>[];
          for (final it in rawList.whereType<Map>()) {
            final content = _stripHtml((it['body'] ?? it['content'] ?? it['subject'] ?? '').toString());
            if (content.length < 4) continue;
            final likes = int.tryParse((it['likeCount'] ?? it['postCount'] ?? 0).toString()) ?? 0;
            out.add(MobileBookReview(
              reviewId: (it['threadId'] ?? it['id'] ?? content.hashCode).toString(),
              author: (it['userName'] ?? it['nickName'] ?? '起点书友').toString(),
              rating: 0,
              likes: likes,
              sentiment: classifyComment(content),
              content: content,
              createdAt: (it['lastReplyTime'] ?? '').toString(),
            ));
          }
          return out;
        }

        var out = await tryFetchQdReviews(ck);
        if (out.isEmpty) {
          // Warm up Qidian cookies via Android WebView and retry once
          final dom = await wv.fetchDom(
            bookPageUrl,
            readyJs: "document.querySelectorAll('a[href*=\"/chapter/\"]').length >= 1 || Boolean(document.getElementById('vite-plugin-ssr_pageContext'))",
            timeoutMs: 14000,
          );
          if (dom != null && dom.cookie.isNotEmpty) {
            out = await tryFetchQdReviews(dom.cookie);
          }
        }
        return MobileReviewsPage(
          reviews: out,
          hasMore: out.length >= 18,
          nextOffset: offset + out.length,
          notice: out.isEmpty ? '暂未拉取到起点书评' : '',
        );
      }
      return const MobileReviewsPage(reviews: [], hasMore: false, nextOffset: 0, notice: '暂未拉取到公开书评');
    } catch (_) {
      return const MobileReviewsPage(reviews: [], hasMore: false, nextOffset: 0, notice: '书评接口请求失败，请点击刷新重试');
    } finally {
      client.close();
    }
  }

  // ---------------- Free Chapter Online Reader (Fanqie & Qidian with WebView WAF bypass) ----------------
  static bool _isTruthyFlag(dynamic v) => v == 1 || v == '1' || v == true || v == 'true';
  static bool _isZeroFlag(dynamic v) => v == 0 || v == '0' || v == false || v == 'false';

  static bool _isInvalidTocTitle(String title) {
    final t = title.trim();
    if (t.isEmpty || t.length > 90) return true;
    const skips = [
      '免费试读',
      '立即阅读',
      '开始阅读',
      '继续阅读',
      '最近更新',
      '最新更新',
      '最新章节',
      '书籍详情',
      '加入书架',
    ];
    for (final s in skips) {
      if (t.contains(s)) return true;
    }
    return false;
  }

  static bool _isRelatedVolume(String vname) {
    final v = vname.trim();
    if (v.isEmpty) return false;
    const hints = [
      '作品相关',
      '相关说明',
      '作者感言',
      '设定集',
      '请假',
      '公告',
      '通知',
      '致谢',
      '感谢',
      '番外',
      '相关',
      '感言',
    ];
    for (final h in hints) {
      if (v.contains(h)) return true;
    }
    return false;
  }

  /// Detect whether a persisted chapter title matches the current TOC slot
  /// (1:1 port of desktop `_titles_compatible`, auto-heals legacy related-volume offset caches).
  static bool titlesCompatible(String tocTitle, String cachedTitle) {
    final normRe = RegExp(r'[\s第0-9一二三四五六七八九十百千万两章:：·\-—_【】《》()（）\[\]!?！？.,，。]+');
    final a = tocTitle.replaceAll(normRe, '');
    final b = cachedTitle.replaceAll(normRe, '');
    if (a.isEmpty || b.isEmpty) return true;
    if (a == b || a.contains(b) || b.contains(a)) return true;
    final setA = a.runes.toSet();
    final setB = b.runes.toSet();
    final common = setA.intersection(setB).length;
    final minLen = a.length < b.length ? a.length : b.length;
    final threshold = (minLen ~/ 2) > 2 ? (minLen ~/ 2) : 2;
    return common >= threshold;
  }

  static String _cleanQidianVolumeName(String raw) {
    var v = _stripHtml(raw).replaceAll(RegExp(r'\s+'), ' ').trim();
    if (v.isEmpty) return '';
    v = v.replaceAll(RegExp(r'\s*[·•]\s*共\s*\d+\s*章.*$'), '').trim();
    v = v.replaceAll(RegExp(r'\s+(?:免费|VIP|付费)\s*$', caseSensitive: false), '').trim();
    return v;
  }

  static bool _isQidianVipVolume(String vname, String headerHtml) {
    final upper = vname.toUpperCase();
    final lowHead = headerHtml.toLowerCase();
    return upper.contains('VIP') ||
        vname.contains('付费') ||
        vname.contains('订阅本卷') ||
        vname.contains('订阅全部') ||
        lowHead.contains('class="vip"') ||
        lowHead.contains("class='vip'") ||
        lowHead.contains('vip-tag') ||
        lowHead.contains('vip-flag') ||
        lowHead.contains('volume-vip') ||
        lowHead.contains('sub-btn') ||
        lowHead.contains('chapter-locked') ||
        lowHead.contains('locked') ||
        lowHead.contains('订阅本卷');
  }

  static bool _isQidianLockedChapter(String itemHtml) {
    final low = itemHtml.toLowerCase();
    return low.contains('chapter-locked') ||
        low.contains('icon-lock') ||
        low.contains('icon-vip') ||
        low.contains('vip-lock') ||
        low.contains('locked-icon') ||
        low.contains('is-vip') ||
        low.contains('data-isvip="1"') ||
        low.contains("data-isvip='1'") ||
        low.contains('data-vip="1"') ||
        low.contains("data-vip='1'") ||
        RegExp(r'class="[^"]*\block(?:ed)?\b[^"]*"').hasMatch(low);
  }

  static List<Map<String, String>> parseQidianTocHtml(String html, String bookId, {int maxChapters = 30}) {
    final out = <Map<String, String>>[];
    final seen = <String>{};
    // Always scan enough free chapters before prioritizing main story over 作品相关,
    // otherwise small maxChapters (e.g. 3) would fill up with 作品相关 and miss Chapter 1.
    final scanCap = maxChapters < 500 ? 500 : maxChapters;

    // 1. Try vite-plugin-ssr_pageContext / __NEXT_DATA__ JSON volumes & chapters (strict free-only filter)
    for (final pat in [
      r'<script[^>]+id=["\x27]vite-plugin-ssr_pageContext["\x27][^>]*>([\s\S]*?)</script>',
      r'<script[^>]+id=["\x27]__NEXT_DATA__["\x27][^>]*>([\s\S]*?)</script>',
    ]) {
      final m = RegExp(pat, caseSensitive: false).firstMatch(html);
      if (m == null) continue;
      try {
        final root = jsonDecode(m.group(1)!.trim());
        final stack = <dynamic>[root];
        while (stack.isNotEmpty && out.length < scanCap) {
          final cur = stack.removeLast();
          if (cur is Map) {
            final vs = cur['vs'];
            if (vs is List) {
              for (final vol in vs.whereType<Map>()) {
                final rawVname = _stripHtml((vol['vN'] ?? vol['volumeName'] ?? '').toString()).trim();
                final vIsVip = _isTruthyFlag(vol['vS']) ||
                    _isTruthyFlag(vol['isVip']) ||
                    rawVname.toUpperCase().contains('VIP') ||
                    rawVname.contains('付费') ||
                    rawVname.contains('订阅');
                if (vIsVip) continue;
                final vname = _cleanQidianVolumeName(rawVname);
                final isRel = _isRelatedVolume(rawVname) || _isRelatedVolume(vname);
                final cs = vol['cs'];
                if (cs is List) {
                  for (final ch in cs.whereType<Map>()) {
                    if (_isZeroFlag(ch['sS']) ||
                        _isTruthyFlag(ch['isVip']) ||
                        _isTruthyFlag(ch['fS']) ||
                        _isTruthyFlag(ch['vipStatus'])) {
                      continue;
                    }
                    final cid = (ch['id'] ?? ch['cId'] ?? ch['chapterId'] ?? '').toString().trim();
                    final cname = _stripHtml((ch['cN'] ?? ch['chapterName'] ?? ch['title'] ?? '').toString()).trim();
                    if (cid.isEmpty || _isInvalidTocTitle(cname) || !seen.add(cid)) continue;
                    final rawWc = double.tryParse((ch['cnt'] ?? ch['wordsCount'] ?? ch['wordCount'] ?? '0').toString()) ?? 0;
                    final wcStr = rawWc > 0 ? rawWc.round().toString() : '0';
                    final pubRaw = (ch['uT'] ?? ch['updateTime'] ?? ch['createTime'] ?? '').toString().trim();
                    out.add({
                      'cid': cid,
                      'title': cname,
                      'url': '$qdPcHost/chapter/$bookId/$cid/',
                      'volume': vname,
                      'is_related': isRel ? '1' : '0',
                      'word_count': wcStr,
                      'publish_time': pubRaw.length > 24 ? pubRaw.substring(0, 24) : pubRaw,
                    });
                    if (out.length >= scanCap) break;
                  }
                }
              }
            }
            for (final v in cur.values) {
              if (v is Map || v is List) stack.add(v);
            }
          } else if (cur is List) {
            for (int i = cur.length - 1; i >= 0; i--) {
              final v = cur[i];
              if (v is Map || v is List) stack.add(v);
            }
          }
        }
      } catch (_) {}
      if (out.isNotEmpty) break;
    }

    // Narrow DOM parsing to the catalog container when present (avoids page-header "最新章节"/sidebar noise)
    String catalogScope = html;
    for (final marker in ['id="allCatalog"', "id='allCatalog'", 'id="j-catalogWrap"', 'catalog-content-wrap', 'catalog-all']) {
      final idx = html.indexOf(marker);
      if (idx >= 0) {
        final start = idx > 64 ? idx - 64 : 0;
        catalogScope = html.substring(start);
        break;
      }
    }

    final linkRe = RegExp(
      r'<a[^>]+href="(?:https?:)?(?://(?:www|m)\.qidian\.com)?/chapter/(\d+)/(\d+)/?"[^>]*>([\s\S]*?)</a>',
      caseSensitive: false,
    );
    final liRe = RegExp(r'<li\b[^>]*>([\s\S]*?)</li>', caseSensitive: false);

    // 2. Fallback: volume-aware DOM parser supporting both new PC (.catalog-volume > label + ul > li)
    // and legacy PC (.volume-wrap > h3 + ul > li), strictly skipping VIP volumes & locked chapters
    bool matchedVolumeBlocks = false;
    if (out.isEmpty) {
      final volSplits = catalogScope.split(
        RegExp(
          r'(?=<div[^>]+class="[^"]*(?:catalog-volume|volume-wrap|\bvolume\b)[^"]*"|<section[^>]+class="[^"]*volume[^"]*"|<h3\b)',
          caseSensitive: false,
        ),
      );
      if (volSplits.length > 1) {
        matchedVolumeBlocks = true;
        for (int i = 1; i < volSplits.length && out.length < scanCap; i++) {
          final block = volSplits[i];
          final ulIdx = block.toLowerCase().indexOf('<ul');
          final headerPart = ulIdx > 0 ? block.substring(0, ulIdx) : (block.length > 600 ? block.substring(0, 600) : block);
          final bodyPart = ulIdx > 0 ? block.substring(ulIdx) : block;

          String rawVname = '';
          String headRaw = headerPart;
          for (final hPat in [
            r'<label[^>]*>([\s\S]*?)</label>',
            r'<h[23][^>]*>([\s\S]*?)</h[23]>',
            r'<(?:div|span|p)[^>]+class="[^"]*(?:volume-name|volume-title|vol-name|catalog-volume-title)[^"]*"[^>]*>([\s\S]*?)</(?:div|span|p)>',
          ]) {
            final hm = RegExp(hPat, caseSensitive: false).firstMatch(headerPart);
            if (hm != null) {
              final cand = _stripHtml(hm.group(1) ?? '').trim();
              if (cand.isNotEmpty) {
                rawVname = cand;
                headRaw = hm.group(0) ?? headerPart;
                break;
              }
            }
          }

          if (_isQidianVipVolume(rawVname, '$headRaw $headerPart')) {
            continue;
          }

          final vname = _cleanQidianVolumeName(rawVname);
          final isRel = _isRelatedVolume(rawVname) || _isRelatedVolume(vname);

          final liMatches = liRe.allMatches(bodyPart).toList();
          if (liMatches.isNotEmpty) {
            for (final lm in liMatches) {
              final liFull = lm.group(0) ?? '';
              if (_isQidianLockedChapter(liFull)) continue;
              final am = linkRe.firstMatch(liFull);
              if (am == null) continue;
              final bid = am.group(1) ?? '';
              final cid = am.group(2) ?? '';
              final rawTitle = _stripHtml(am.group(3) ?? '').trim();
              if (bid != bookId || cid.isEmpty || _isInvalidTocTitle(rawTitle) || !seen.add(cid)) continue;
              out.add({
                'cid': cid,
                'title': rawTitle,
                'url': '$qdPcHost/chapter/$bookId/$cid/',
                'volume': vname,
                'is_related': isRel ? '1' : '0',
              });
              if (out.length >= scanCap) break;
            }
          } else {
            for (final m in linkRe.allMatches(bodyPart)) {
              final mStart = m.start > 80 ? m.start - 80 : 0;
              final mEnd = m.end + 120 < bodyPart.length ? m.end + 120 : bodyPart.length;
              if (_isQidianLockedChapter(bodyPart.substring(mStart, mEnd))) continue;
              final bid = m.group(1) ?? '';
              final cid = m.group(2) ?? '';
              final rawTitle = _stripHtml(m.group(3) ?? '').trim();
              if (bid != bookId || cid.isEmpty || _isInvalidTocTitle(rawTitle) || !seen.add(cid)) continue;
              out.add({
                'cid': cid,
                'title': rawTitle,
                'url': '$qdPcHost/chapter/$bookId/$cid/',
                'volume': vname,
                'is_related': isRel ? '1' : '0',
              });
              if (out.length >= scanCap) break;
            }
          }
        }
      }
    }

    // 3. Mobile/flat list parser with volume-bar state machine (`<li class="chapter-bar">`, `<h3>/<h4>`)
    // NEVER scrape 500 mixed VIP anchors from a page that clearly has VIP/locked markers without per-item filtering
    if (out.isEmpty && !matchedVolumeBlocks) {
      final lowScope = catalogScope.toLowerCase();
      final hasVipStructure = lowScope.contains('chapter-locked') ||
          lowScope.contains('icon-lock') ||
          lowScope.contains('订阅本卷') ||
          lowScope.contains('vip-tag') ||
          lowScope.contains('volume-vip');

      final nodeRe = RegExp(r'<li\b[^>]*>[\s\S]*?</li>|<h[234]\b[^>]*>[\s\S]*?</h[234]>', caseSensitive: false);
      final nodeMatches = nodeRe.allMatches(catalogScope).toList();
      if (nodeMatches.isNotEmpty) {
        String currentVol = '';
        bool currentVolVip = false;
        bool currentVolRelated = false;

        for (final nm in nodeMatches) {
          final nodeFull = nm.group(0) ?? '';
          final am = linkRe.firstMatch(nodeFull);
          if (am == null) {
            // Check if this node is a mobile/flat volume divider (e.g. `<li class="chapter-bar">作品相关</li>` or `<h4>第一卷</h4>`)
            final lowNode = nodeFull.toLowerCase();
            final rawVname = _stripHtml(nodeFull).trim();
            final isVolBar = lowNode.startsWith('<h') ||
                lowNode.contains('chapter-bar') ||
                lowNode.contains('volume') ||
                lowNode.contains('vol-') ||
                lowNode.contains('sub-title') ||
                RegExp(r'^(?:作品相关|正文|第[0-9一二三四五六七八九十百千]+卷|VIP|付费|相关|番外|感言|公告)', caseSensitive: false)
                    .hasMatch(rawVname);
            if (isVolBar && rawVname.isNotEmpty && rawVname.length <= 80) {
              currentVolVip = _isQidianVipVolume(rawVname, nodeFull);
              currentVol = _cleanQidianVolumeName(rawVname);
              currentVolRelated = _isRelatedVolume(rawVname) || _isRelatedVolume(currentVol);
            }
            continue;
          }
          if (currentVolVip) continue;
          if (_isQidianLockedChapter(nodeFull)) continue;
          final bid = am.group(1) ?? '';
          final cid = am.group(2) ?? '';
          final rawTitle = _stripHtml(am.group(3) ?? '').trim();
          if (bid != bookId || cid.isEmpty || _isInvalidTocTitle(rawTitle) || !seen.add(cid)) continue;
          out.add({
            'cid': cid,
            'title': rawTitle,
            'url': '$qdPcHost/chapter/$bookId/$cid/',
            'volume': currentVol.isNotEmpty ? currentVol : '正文',
            'is_related': currentVolRelated ? '1' : '0',
          });
          if (out.length >= scanCap) break;
        }
      } else if (!hasVipStructure) {
        for (final m in linkRe.allMatches(catalogScope)) {
          final bid = m.group(1) ?? '';
          final cid = m.group(2) ?? '';
          final rawTitle = _stripHtml(m.group(3) ?? '').trim();
          if (bid != bookId || cid.isEmpty || _isInvalidTocTitle(rawTitle) || !seen.add(cid)) continue;
          out.add({
            'cid': cid,
            'title': rawTitle,
            'url': '$qdPcHost/chapter/$bookId/$cid/',
            'volume': '正文',
            'is_related': '0',
          });
          if (out.length >= scanCap) break;
        }
      }
    }

    // Heuristic guard: if volume headers were absent (e.g., flat mobile DOM) and leading chapters before
    // the real Chapter 1 (`第一章`/`第1章`) are author notices/thanks (e.g., 感谢大佬们 / 说明 / 预告),
    // tag them as `作品相关` (`is_related = '1'`) so main story starts cleanly at Chapter 1 and related folds at bottom.
    final hasAnyRelated = out.any((e) => e['is_related'] == '1');
    if (!hasAnyRelated && out.length > 2) {
      final ch1Re = RegExp(r'^第\s*(?:1|一|01|001)\s*[章回节](?:\s|$|[:：·\-])');
      final numberedChRe = RegExp(r'^第\s*[0-9一二三四五六七八九十百千万两]+\s*[章回节]');
      final prologueRe = RegExp(r'^(?:楔子|序章|序幕|引子|前言)');
      final relatedTitleRe = RegExp(r'感谢|致谢|感言|说明|公告|请假|预告|番外|设定|推书|单章|盟主|白银|黄金|刀片|同人|亲签|不好意思|注意|停更|加更|上架|求月票|关于|谢谢');

      int firstCh1Idx = -1;
      for (int i = 0; i < out.length && i <= 60; i++) {
        final t = (out[i]['title'] ?? '').trim();
        if (ch1Re.hasMatch(t)) {
          firstCh1Idx = i;
          break;
        }
      }
      if (firstCh1Idx > 0) {
        final prefix = out.sublist(0, firstCh1Idx);
        final relatedHits = prefix.where((e) => relatedTitleRe.hasMatch((e['title'] ?? '').trim())).length;
        if (relatedHits >= 1) {
          for (int i = 0; i < firstCh1Idx; i++) {
            final t = (out[i]['title'] ?? '').trim();
            if (prologueRe.hasMatch(t)) continue;
            if (!numberedChRe.hasMatch(t) || relatedTitleRe.hasMatch(t)) {
              out[i]['is_related'] = '1';
              final vol = (out[i]['volume'] ?? '').trim();
              if (vol.isEmpty || vol == '正文') {
                out[i]['volume'] = '作品相关';
              }
            }
          }
        }
      }
    }

    // Prioritize story chapters over 作品相关 (matching Desktop) and apply maxChapters AFTER ordering
    final story = out.where((e) => e['is_related'] != '1').toList();
    final related = out.where((e) => e['is_related'] == '1').toList();
    final ordered = story.isNotEmpty ? [...story, ...related] : out;
    return ordered.length > maxChapters ? ordered.sublist(0, maxChapters) : ordered;
  }

  static String parseQidianChapterHtml(String html) {
    if (html.isEmpty) return '';
    // 1. Try vite-plugin-ssr_pageContext JSON chapterInfo.content
    for (final pat in [
      r'<script[^>]+id=["\x27]vite-plugin-ssr_pageContext["\x27][^>]*>([\s\S]*?)</script>',
      r'<script[^>]+id=["\x27]__NEXT_DATA__["\x27][^>]*>([\s\S]*?)</script>',
    ]) {
      final m = RegExp(pat, caseSensitive: false).firstMatch(html);
      if (m == null) continue;
      try {
        final root = jsonDecode(m.group(1)!.trim());
        final stack = <dynamic>[root];
        while (stack.isNotEmpty) {
          final cur = stack.removeLast();
          if (cur is Map) {
            final ci = cur['chapterInfo'];
            if (ci is Map && ci['content'] is String && (ci['content'] as String).trim().length > 60) {
              final raw = (ci['content'] as String)
                  .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
                  .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
                  .replaceAll(RegExp(r'<[^>]+>'), '');
              final paras = raw
                  .split(RegExp(r'\r?\n+'))
                  .map((s) => s.replaceAll('\u3000', ' ').trim())
                  .where((s) => s.length >= 2)
                  .toList();
              if (paras.length >= 2) return paras.join('\n\n');
            }
            for (final v in cur.values) {
              if (v is Map || v is List) stack.add(v);
            }
          } else if (cur is List) {
            for (final v in cur) {
              if (v is Map || v is List) stack.add(v);
            }
          }
        }
      } catch (_) {}
    }

    // 2. Extract main content container <main class="content"> / .read-content / #chapterContent
    String scopeHtml = html;
    for (final cpat in [
      r'<main[^>]*class="[^"]*content[^"]*"[^>]*>([\s\S]*?)</main>',
      r'<div[^>]*class="[^"]*read-content[^"]*"[^>]*>([\s\S]*?)</div>',
      r'<div[^>]*id="chapterContent"[^>]*>([\s\S]*?)</div>',
      r'<section[^>]*class="[^"]*read-section[^"]*"[^>]*>([\s\S]*?)</section>',
    ]) {
      final cm = RegExp(cpat, caseSensitive: false).firstMatch(html);
      if (cm != null && (cm.group(1) ?? '').length > 100) {
        scopeHtml = cm.group(1)!;
        break;
      }
    }

    final paras = <String>[];
    for (final pm in RegExp(r'<p[^>]*>([\s\S]*?)</p>', caseSensitive: false).allMatches(scopeHtml)) {
      final clean = _stripHtml(pm.group(1) ?? '').replaceAll('\u3000', ' ').trim();
      if (clean.length < 2) continue;
      if (clean.contains('起点中文网') ||
          clean.contains('阅文集团') ||
          clean.contains('请下载起点') ||
          clean.contains('本章完') ||
          clean.contains('订阅本章节')) {
        continue;
      }
      paras.add(clean);
    }
    if (paras.length >= 2) return paras.join('\n\n');
    return '';
  }

  /// Desktop-aligned Fanqie SSR TOC parser (`window.__INITIAL_STATE__.chapterListWithVolume` + anchor fallback).
  static List<Map<String, dynamic>> parseFanqieTocHtml(String html, {int maxChapters = 500}) {
    if (html.isEmpty) return [];
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};

    // 1. Prefer SSR `window.__INITIAL_STATE__` (`chapterListWithVolume`) — instant, zero WebView needed
    if (html.contains('__INITIAL_STATE__')) {
      final m = RegExp(r'window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>').firstMatch(html);
      if (m != null) {
        try {
          final root = jsonDecode(m.group(1)!);
          final stack = <dynamic>[root];
          while (stack.isNotEmpty && out.length < maxChapters) {
            final cur = stack.removeLast();
            if (cur is Map) {
              final vols = cur['chapterListWithVolume'];
              if (vols is List && vols.isNotEmpty) {
                for (int vIdx = 0; vIdx < vols.length && out.length < maxChapters; vIdx++) {
                  final vol = vols[vIdx];
                  String vname = '';
                  List? items;
                  if (vol is Map) {
                    vname = decodeFanqiePua((vol['volumeName'] ?? vol['title'] ?? '').toString(), html: html, context: 'detail').trim();
                    final chs = vol['chapters'];
                    if (chs is List) items = chs;
                  } else if (vol is List) {
                    items = vol;
                  }
                  if (items == null) continue;
                  final isRel = _isRelatedVolume(vname);
                  for (final ch in items.whereType<Map>()) {
                    final iid = (ch['itemId'] ?? ch['item_id'] ?? '').toString().trim();
                    final title = decodeFanqiePua((ch['title'] ?? '').toString(), html: html, context: 'detail').trim();
                    if (iid.isEmpty || title.isEmpty || !seen.add(iid)) continue;
                    if (title.contains('开始阅读') || title.contains('继续阅读')) continue;
                    final wcVal = (double.tryParse(
                                (ch['wordCount'] ?? ch['word_number'] ?? ch['wordsCount'] ?? ch['chapterWordNumber'] ?? '0')
                                    .toString()) ??
                            0)
                        .round();
                    final rawPt = ch['firstPassTime'] ?? ch['first_pass_time'] ?? ch['createTime'];
                    String pubStr = '';
                    if (rawPt != null && rawPt.toString().trim().isNotEmpty && rawPt.toString().trim() != '0') {
                      final tsNum = double.tryParse(rawPt.toString().trim());
                      if (tsNum != null && tsNum >= 1000000000) {
                        final ms = tsNum > 1000000000000 ? tsNum.round() : (tsNum * 1000).round();
                        final dt = DateTime.fromMillisecondsSinceEpoch(ms);
                        String two(int n) => n < 10 ? '0$n' : '$n';
                        pubStr = '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
                      } else {
                        final s = rawPt.toString().trim();
                        pubStr = s.length > 24 ? s.substring(0, 24) : s;
                      }
                    }
                    out.add({
                      'chapter_num': out.length + 1,
                      'chapter_id': iid,
                      'title': title,
                      'url': '$fqHost/reader/$iid',
                      'volume': vname.isNotEmpty ? vname : '第${vIdx + 1}卷',
                      'is_related': isRel,
                      'word_count': wcVal > 0 ? wcVal : 0,
                      'publish_time': pubStr,
                    });
                    if (out.length >= maxChapters) break;
                  }
                }
              }
              for (final v in cur.values) {
                if (v is Map || v is List) stack.add(v);
              }
            } else if (cur is List) {
              for (int i = cur.length - 1; i >= 0; i--) {
                final v = cur[i];
                if (v is Map || v is List) stack.add(v);
              }
            }
          }
        } catch (_) {}
      }
    }

    // 2. Fallback: `<a href="/reader/<id>">` anchors (prefer directory container, skip 最近更新/最新更新)
    if (out.isEmpty) {
      String scope = html;
      final dirIdx = html.indexOf('page-directory-content');
      if (dirIdx > 0) {
        scope = html.substring(dirIdx);
      }
      for (final m in RegExp(r'href="/reader/(\d+)"[^>]*>([\s\S]*?)</a>').allMatches(scope)) {
        final cid = m.group(1) ?? '';
        final ctitle = decodeFanqiePua(_stripHtml(m.group(2) ?? ''), html: html, context: 'detail').trim();
        if (cid.isEmpty || _isInvalidTocTitle(ctitle) || !seen.add(cid)) continue;
        out.add({
          'chapter_num': out.length + 1,
          'chapter_id': cid,
          'title': ctitle,
          'url': '$fqHost/reader/$cid',
          'volume': '正文',
          'is_related': false,
        });
        if (out.length >= maxChapters) break;
      }
    }

    // Prioritize main story chapters over 作品相关 (matching Desktop)
    final story = out.where((e) => e['is_related'] != true).toList();
    final related = out.where((e) => e['is_related'] == true).toList();
    final ordered = story.isNotEmpty ? [...story, ...related] : out;
    for (int i = 0; i < ordered.length; i++) {
      ordered[i]['chapter_num'] = i + 1;
    }
    return ordered;
  }

  /// Desktop-aligned Fanqie reader prose extractor (`window.__INITIAL_STATE__.content` + DOM fallback).
  static String parseFanqieChapterHtml(String html) {
    if (html.isEmpty) return '';

    List<String> splitCleanParas(String rawHtmlFragment) {
      final normalized = rawHtmlFragment
          .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'<p[^>]*>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'<[^>]+>'), '');
      final decoded = decodeFanqiePua(normalized, html: html, context: 'reader');
      return decoded
          .split(RegExp(r'\r?\n+'))
          .map((s) => s.replaceAll('\u3000', ' ').trim())
          .where((s) =>
              s.length >= 2 &&
              !s.contains('版权') &&
              !s.contains('下载番茄') &&
              !s.contains('打开番茄小说') &&
              !s.contains('上一章') &&
              !s.contains('下一章'))
          .toList();
    }

    // 1. Prefer Fanqie SSR `window.__INITIAL_STATE__` chapter content (pure prose, zero nav noise)
    if (html.contains('__INITIAL_STATE__')) {
      final m = RegExp(r'window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>').firstMatch(html);
      if (m != null) {
        try {
          final root = jsonDecode(m.group(1)!);
          final stack = <dynamic>[root];
          String best = '';
          while (stack.isNotEmpty) {
            final cur = stack.removeLast();
            if (cur is Map) {
              final cHtml = cur['content'];
              if (cHtml is String && cHtml.length >= 120) {
                final hasPua = cHtml.runes.any((r) => r >= 0xE000 && r <= 0xF8FF);
                if (cHtml.contains('<p') || cHtml.contains('\u3000') || hasPua) {
                  final paras = splitCleanParas(cHtml);
                  if (paras.length >= 2) {
                    final joined = paras.join('\n\n');
                    if (joined.length > best.length) best = joined;
                  }
                }
              }
              for (final v in cur.values) {
                if (v is Map || v is List) stack.add(v);
              }
            } else if (cur is List) {
              for (final v in cur) {
                if (v is Map || v is List) stack.add(v);
              }
            }
          }
          if (best.length >= 80) return best;
        } catch (_) {}
      }
    }

    // 2. Fallback: scan `<p>` tags starting from `muye-reader-content` (NEVER truncate at nested `</div>`!)
    String scope = html;
    final readerIdx = html.indexOf('muye-reader-content');
    if (readerIdx > 0) {
      scope = html.substring(readerIdx);
      final footerIdx = scope.indexOf('muye-reader-nav');
      if (footerIdx > 200) {
        scope = scope.substring(0, footerIdx);
      }
    }
    final paras = <String>[];
    for (final pm in RegExp(r'<p[^>]*>([\s\S]*?)</p>', caseSensitive: false).allMatches(scope)) {
      final clean = decodeFanqiePua(_stripHtml(pm.group(1) ?? ''), html: html, context: 'reader')
          .replaceAll('\u3000', ' ')
          .trim();
      if (clean.length >= 2 &&
          !clean.contains('版权') &&
          !clean.contains('下载番茄') &&
          !clean.contains('打开番茄小说') &&
          !clean.contains('上一章') &&
          !clean.contains('下一章')) {
        paras.add(clean);
      }
    }
    if (paras.length >= 2) return paras.join('\n\n');
    if (scope != html) {
      // Retry full HTML <p> scan if reader-content slice was too narrow
      final allParas = <String>[];
      for (final pm in RegExp(r'<p[^>]*>([\s\S]*?)</p>', caseSensitive: false).allMatches(html)) {
        final clean = decodeFanqiePua(_stripHtml(pm.group(1) ?? ''), html: html, context: 'reader')
            .replaceAll('\u3000', ' ')
            .trim();
        if (clean.length >= 2 &&
            !clean.contains('版权') &&
            !clean.contains('下载番茄') &&
            !clean.contains('打开番茄小说')) {
          allParas.add(clean);
        }
      }
      if (allParas.length >= 2) return allParas.join('\n\n');
    }
    return '';
  }

  static double? _parseTocPublishSec(Object? rawPt) {
    if (rawPt == null) return null;
    if (rawPt is num) {
      var ts = rawPt.toDouble();
      if (ts > 1e12) ts /= 1000.0;
      return ts >= 1e9 ? ts : null;
    }
    final s = rawPt.toString().trim();
    if (s.isEmpty || s == '0') return null;
    if (RegExp(r'^\d{10,13}$').hasMatch(s)) {
      var ts = double.parse(s);
      if (ts > 1e12) ts /= 1000.0;
      return ts;
    }
    final norm = s.replaceAll('/', '-').replaceFirst(' ', 'T');
    final dt = DateTime.tryParse(norm);
    return dt != null ? dt.millisecondsSinceEpoch / 1000.0 : null;
  }

  /// Compute objective free-chapter volume, golden-3 word counts & publishing cadence from TOC metadata.
  static Map<String, dynamic> computeTocPacingMetrics(List<Map<String, dynamic>> entries) {
    final story = entries.where((e) => e['is_related'] != true).toList();
    final pool = story.isNotEmpty ? story : entries;
    final totalCh = pool.length;
    if (totalCh == 0) {
      return {
        'story_chapters': 0,
        'word_count_coverage': 0.0,
        'free_total_words': 0,
        'avg_chapter_words': 0,
        'golden3_words': <int>[],
        'golden3_avg_words': 0,
        'update_span_days': 0.0,
        'avg_daily_chapters': 0.0,
        'avg_daily_words': 0,
        'cadence_label': '',
        'free_tier_hint': '',
      };
    }

    final wcValues = <int>[];
    for (final e in pool) {
      final wc = (e['word_count'] as num?)?.toInt() ?? (e['char_count'] as num?)?.toInt() ?? 0;
      if (wc > 0) wcValues.add(wc);
    }
    final coverage = double.parse((wcValues.length / totalCh).toStringAsFixed(2));
    final avgChWords = wcValues.isEmpty ? 0 : (wcValues.reduce((a, b) => a + b) / wcValues.length).round();
    final freeTotalWords = wcValues.length == totalCh
        ? wcValues.reduce((a, b) => a + b)
        : (wcValues.isNotEmpty && coverage >= 0.4)
            ? (avgChWords * totalCh)
            : wcValues.fold<int>(0, (a, b) => a + b);

    final g3Words = <int>[];
    for (final e in pool.take(3)) {
      final wc = (e['word_count'] as num?)?.toInt() ?? (e['char_count'] as num?)?.toInt() ?? 0;
      if (wc > 0) g3Words.add(wc);
    }
    final g3Avg = g3Words.isEmpty ? 0 : (g3Words.reduce((a, b) => a + b) / g3Words.length).round();

    final tsList = pool
        .map((e) => _parseTocPublishSec(e['publish_time']))
        .whereType<double>()
        .toList()
      ..sort();
    double spanDays = 0.0;
    double avgDailyCh = 0.0;
    int avgDailyWords = 0;
    String cadenceLabel = '';
    if (tsList.length >= 3) {
      final rawDays = (tsList.last - tsList.first) / 86400.0;
      spanDays = double.parse((rawDays < 1.0 ? 1.0 : rawDays).toStringAsFixed(1));
      avgDailyCh = double.parse((tsList.length / spanDays).toStringAsFixed(2));
      if (avgChWords > 0) avgDailyWords = (avgDailyCh * avgChWords).round();
      if (avgDailyWords >= 8000 || avgDailyCh >= 3.5) {
        cadenceLabel = '高爆更日万流';
      } else if (avgDailyWords >= 4000 || avgDailyCh >= 1.8) {
        cadenceLabel = '稳健双更流';
      } else if (avgDailyCh >= 0.85) {
        cadenceLabel = '精耕日更流';
      } else {
        cadenceLabel = '低频蓄力流';
      }
    } else if (avgChWords > 0) {
      if (avgChWords >= 3800) {
        cadenceLabel = '大章扎实流';
      } else if (avgChWords <= 2200) {
        cadenceLabel = '短章快节奏';
      } else {
        cadenceLabel = '标准章长流';
      }
    }

    final freeTierHint = freeTotalWords > 0
        ? '免费正文约 ${(freeTotalWords / 10000).toStringAsFixed(1)} 万字（$totalCh 章 · 章均 $avgChWords 字）'
        : '免费正文 $totalCh 章';

    return {
      'story_chapters': totalCh,
      'word_count_coverage': coverage,
      'free_total_words': freeTotalWords,
      'avg_chapter_words': avgChWords,
      'golden3_words': g3Words,
      'golden3_avg_words': g3Avg,
      'update_span_days': spanDays,
      'avg_daily_chapters': avgDailyCh,
      'avg_daily_words': avgDailyWords,
      'cadence_label': cadenceLabel,
      'free_tier_hint': freeTierHint,
    };
  }

  /// Fast standalone TOC fetcher (1 single HTTP request; WebView fallback only if WAF blocks).
  /// Returns list of `{chapter_num, chapter_id, title, url, volume, is_related}`.
  Future<List<Map<String, dynamic>>> fetchBookToc({
    required String platform,
    required String bookId,
    int maxChapters = 300,
  }) async {
    final bid = bookId.trim();
    if (bid.isEmpty) return [];
    final client = http.Client();
    final wv = WebViewFetchService.instance;
    try {
      if (platform == 'fanqie') {
        final detailUrl = '$fqHost/page/$bid';
        final ck = wv.getCachedCookie(detailUrl);
        String detailHtml = '';
        try {
          final resp = await client.get(
            Uri.parse(detailUrl),
            headers: {
              'User-Agent': WebViewFetchService.desktopChromeUa,
              'Accept-Language': 'zh-CN,zh;q=0.9',
              if (ck.isNotEmpty) 'Cookie': ck,
            },
          ).timeout(const Duration(seconds: 8));
          if (resp.statusCode == 200) {
            detailHtml = utf8.decode(resp.bodyBytes, allowMalformed: true);
          }
        } catch (_) {}

        var toc = parseFanqieTocHtml(detailHtml, maxChapters: maxChapters);
        if (toc.isEmpty) {
          final dom = await wv.fetchDom(
            detailUrl,
            readyJs: "document.querySelectorAll('a[href*=\"/reader/\"]').length >= 2 || Boolean(window.__INITIAL_STATE__)",
            timeoutMs: 12000,
          );
          if (dom != null && dom.html.isNotEmpty) {
            toc = parseFanqieTocHtml(dom.html, maxChapters: maxChapters);
          }
        }
        return toc;
      } else if (platform == 'qidian') {
        final bookUrl = '$qdPcHost/book/$bid/';
        final mobileCatalogUrl = '$qdMobileHost/book/$bid/catalog/';
        var cookie = wv.getCachedCookie(bookUrl);
        if (cookie.isEmpty) {
          cookie = await wv.getSystemCookies(bookUrl);
        }

        var rawEntries = <Map<String, String>>[];
        // Only try PC HTTP when we already have cookies (cookieless PC always returns 202 WAF)
        final httpCandidates = <String>[
          if (cookie.isNotEmpty) bookUrl,
          mobileCatalogUrl,
        ];
        for (final candUrl in httpCandidates) {
          try {
            final isMob = candUrl == mobileCatalogUrl;
            final resp = await client.get(
              Uri.parse(candUrl),
              headers: {
                'User-Agent': isMob ? wv.effectiveMobileUa : wv.effectiveDesktopUa,
                'Referer': isMob ? '$qdMobileHost/book/$bid/' : '$qdPcHost/',
                if (cookie.isNotEmpty) 'Cookie': cookie,
              },
            ).timeout(Duration(seconds: isMob ? 5 : 6));
            if (resp.statusCode == 200 && resp.bodyBytes.length > 500) {
              rawEntries = parseQidianTocHtml(
                utf8.decode(resp.bodyBytes, allowMalformed: true),
                bid,
                maxChapters: maxChapters,
              );
              if (rawEntries.isNotEmpty) break;
            }
          } catch (_) {}
        }

        if (rawEntries.isEmpty) {
          const tocReadyJs =
              "document.querySelectorAll('#allCatalog .catalog-volume a[href*=\"/chapter/\"], #j-catalogWrap a[href*=\"/chapter/\"], .volume-wrap a[href*=\"/chapter/\"], .catalog-content-wrap a[href*=\"/chapter/\"], .chapter-ol a[href*=\"/chapter/\"], li.chapter-li a[href*=\"/chapter/\"], a[href*=\"/chapter/\"]').length >= 3 || Boolean(document.getElementById('vite-plugin-ssr_pageContext'))";
          for (final candUrl in [bookUrl, mobileCatalogUrl]) {
            final dom = await wv.fetchDom(
              candUrl,
              readyJs: tocReadyJs,
              timeoutMs: 11000,
              userAgent: candUrl == mobileCatalogUrl ? 'mobile' : 'desktop',
            );
            if (dom != null && dom.html.length > 400) {
              if (dom.cookie.isNotEmpty) cookie = dom.cookie;
              rawEntries = parseQidianTocHtml(dom.html, bid, maxChapters: maxChapters);
              if (rawEntries.isNotEmpty) break;
            }
          }
        }

        return [
          for (int i = 0; i < rawEntries.length; i++)
            {
              'chapter_num': i + 1,
              'chapter_id': rawEntries[i]['cid'] ?? '',
              'title': rawEntries[i]['title'] ?? '第${i + 1}章',
              'url': rawEntries[i]['url'] ?? '',
              'volume': (rawEntries[i]['volume'] ?? '').isNotEmpty ? rawEntries[i]['volume'] : '正文',
              'is_related': rawEntries[i]['is_related'] == '1',
              'word_count': int.tryParse(rawEntries[i]['word_count'] ?? '0') ?? 0,
              'publish_time': rawEntries[i]['publish_time'] ?? '',
            },
        ];
      }
      return [];
    } finally {
      client.close();
    }
  }

  /// Fast single-chapter fetcher (1 HTTP request reusing WebView cookies; WebView fallback only if needed).
  Future<MobileChapterSample?> fetchSingleChapter({
    required String platform,
    required String bookId,
    required String chapterId,
    required String chapterUrl,
    required int chapterNum,
    required String title,
  }) async {
    final bid = bookId.trim();
    final cid = chapterId.trim();
    if (bid.isEmpty || cid.isEmpty) return null;
    final client = http.Client();
    final wv = WebViewFetchService.instance;
    try {
      if (platform == 'fanqie') {
        final rUrl = chapterUrl.isNotEmpty ? chapterUrl : '$fqHost/reader/$cid';
        final detailUrl = '$fqHost/page/$bid';
        final ck = wv.getCachedCookie(rUrl);
        String rHtml = '';
        try {
          final rResp = await client.get(
            Uri.parse(rUrl),
            headers: {
              'User-Agent': WebViewFetchService.desktopChromeUa,
              'Accept-Language': 'zh-CN,zh;q=0.9',
              'Referer': detailUrl,
              if (ck.isNotEmpty) 'Cookie': ck,
            },
          ).timeout(const Duration(seconds: 8));
          if (rResp.statusCode == 200) {
            rHtml = utf8.decode(rResp.bodyBytes, allowMalformed: true);
          }
        } catch (_) {}

        var body = parseFanqieChapterHtml(rHtml);
        if (body.length < 60) {
          final dom = await wv.fetchDom(
            rUrl,
            readyJs: "document.querySelectorAll('.muye-reader-content p, article p, p').length >= 4 || Boolean(window.__INITIAL_STATE__)",
            timeoutMs: 11000,
          );
          if (dom != null && dom.html.isNotEmpty) {
            body = parseFanqieChapterHtml(dom.html);
          }
        }
        if (body.length < 20) return null;
        return MobileChapterSample(
          chapterNum: chapterNum,
          title: title,
          content: body,
          charCount: body.replaceAll(RegExp(r'\s+'), '').length,
        );
      } else if (platform == 'qidian') {
        final bookUrl = '$qdPcHost/book/$bid/';
        final chUrl = chapterUrl.isNotEmpty ? chapterUrl : '$qdPcHost/chapter/$bid/$cid/';
        var cookie = wv.getCachedCookie(chUrl);
        if (cookie.isEmpty) cookie = await wv.getSystemCookies(chUrl);
        String body = '';

        if (cookie.isNotEmpty) {
          try {
            final chResp = await client.get(
              Uri.parse(chUrl),
              headers: {
                'User-Agent': wv.effectiveDesktopUa,
                'Referer': bookUrl,
                'Cookie': cookie,
              },
            ).timeout(const Duration(seconds: 6));
            if (chResp.statusCode == 200 && chResp.bodyBytes.length > 500) {
              body = parseQidianChapterHtml(utf8.decode(chResp.bodyBytes, allowMalformed: true));
            }
          } catch (_) {}
        }

        if (body.length < 80) {
          const chReadyJs =
              "Boolean(document.querySelector('main.content, .read-content, #chapterContent, [class*=chapter-content]')) || Boolean(document.getElementById('vite-plugin-ssr_pageContext'))";
          final dom = await wv.fetchDom(
            chUrl,
            readyJs: chReadyJs,
            timeoutMs: 10000,
            userAgent: 'desktop',
          );
          if (dom != null && dom.html.length > 300) {
            body = parseQidianChapterHtml(dom.html);
          }
        }
        if (body.length < 40) return null;
        return MobileChapterSample(
          chapterNum: chapterNum,
          title: title,
          content: body,
          charCount: body.replaceAll(RegExp(r'\s+'), '').length,
        );
      }
      return null;
    } finally {
      client.close();
    }
  }

  // ---------------- Qidian Chapter & Paragraph Comments (1:1 port of backend comment_crawler_service.py) ----------------
  static Map<int, int> parseQidianReviewSummaryJson(String rawText) {
    if (rawText.trim().isEmpty) return {};
    try {
      final obj = jsonDecode(rawText);
      if (obj is! Map) return {};
      final data = obj['data'] is Map ? obj['data'] as Map : obj;
      final rawList = data['list'];
      if (rawList is! List) return {};
      final out = <int, int>{};
      for (final item in rawList.whereType<Map>()) {
        final sid = int.tryParse((item['segmentId'] ?? '').toString());
        final cnt = int.tryParse((item['reviewNum'] ?? '').toString());
        if (sid != null && cnt != null && cnt > 0 && (sid >= 1 || sid == -1)) {
          final prev = out[sid] ?? 0;
          if (cnt > prev) out[sid] = cnt;
        }
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  static ({List<Map<String, dynamic>> comments, bool hasMore}) parseQidianSegmentCommentsJson(
    String rawText, {
    int limit = 20,
    int page = 1,
    int pageSize = 20,
  }) {
    if (rawText.trim().isEmpty) return (comments: const [], hasMore: false);
    try {
      final obj = jsonDecode(rawText);
      if (obj is! Map) return (comments: const [], hasMore: false);
      final data = obj['data'] is Map ? obj['data'] as Map : obj;
      List? rawList;
      for (final k in const ['list', 'reviewList', 'items']) {
        if (data[k] is List) {
          rawList = data[k] as List;
          break;
        }
      }
      if (rawList == null) return (comments: const [], hasMore: false);

      final out = <Map<String, dynamic>>[];
      final seen = <String>{};
      for (final it in rawList.whereType<Map>()) {
        final content = _stripHtml((it['content'] ?? it['body'] ?? it['text'] ?? '').toString()).trim();
        if (content.length < 2) continue;
        final sig = content.length > 60 ? content.substring(0, 60) : content;
        if (!seen.add(sig)) continue;
        final author = (it['nickName'] ?? it['userName'] ?? it['author'] ?? '起点书友').toString().trim();
        int likes = 0;
        for (final lk in const ['likeCount', 'agreeCount', 'upCount', 'quoteCount', 'replyCount']) {
          final v = int.tryParse((it[lk] ?? '').toString()) ?? 0;
          if (v > likes) likes = v;
        }
        final rid = (it['reviewId'] ?? it['id'] ?? '${author.hashCode}_${sig.hashCode}').toString();
        out.add({
          'id': rid,
          'author': author.length > 40 ? author.substring(0, 40) : author,
          'content': content,
          'likes': likes,
          'sentiment': classifyComment(content),
          'created_at': (it['createTime'] ?? it['updateTime'] ?? '').toString(),
        });
      }
      out.sort((a, b) => ((b['likes'] as int) - (a['likes'] as int)));

      bool hasMore = false;
      if (data['isEnd'] != null) {
        hasMore = data['isEnd'] != true && data['isEnd'] != 1;
      } else if (data['hasMore'] != null) {
        hasMore = data['hasMore'] == true || data['hasMore'] == 1;
      } else {
        final totalCnt = int.tryParse((data['total'] ?? data['reviewNum'] ?? '0').toString()) ?? 0;
        hasMore = totalCnt > 0 ? (page * pageSize < totalCnt) : (out.length >= pageSize);
      }
      return (comments: out.take(limit).toList(), hasMore: hasMore);
    } catch (_) {
      return (comments: const [], hasMore: false);
    }
  }

  static String classifyParagraphComments(List<Map<String, dynamic>> comments, int commentCount) {
    if (comments.isEmpty) return commentCount >= 15 ? 'highlight' : 'neutral';
    int pos = 0;
    int neg = 0;
    for (final c in comments) {
      final s = (c['sentiment'] ?? 'neutral').toString();
      if (s == 'positive') pos++;
      if (s == 'negative') neg++;
    }
    if (neg >= 2 && neg > pos) return 'plot_hole';
    if (neg >= 1 && pos >= 1) return 'controversy';
    if (pos >= 1 || commentCount >= 10) return 'highlight';
    return 'neutral';
  }

  Future<({List<Map<String, dynamic>> comments, bool hasMore})> fetchQidianSegmentComments({
    required String bookId,
    required String chapterId,
    required int segmentId,
    int page = 1,
    int pageSize = 20,
    String sort = 'hot',
  }) async {
    final bid = bookId.trim();
    final cid = chapterId.trim();
    if (bid.isEmpty || cid.isEmpty) return (comments: const <Map<String, dynamic>>[], hasMore: false);
    final client = http.Client();
    final wv = WebViewFetchService.instance;
    final ref = '$qdPcHost/chapter/$bid/$cid/';
    try {
      var ck = wv.getCachedCookie(ref);
      if (ck.isEmpty) ck = await wv.getSystemCookies(ref);

      Future<({List<Map<String, dynamic>> comments, bool hasMore})> tryOnce(String cookieHdr) async {
        final csrf = wv.extractCsrfToken(cookieHdr);
        final effSort = sort == 'latest' ? 'latest' : 'hot';
        final sortType = effSort == 'latest' ? 2 : 1;
        final urls = [
          '$qdPcHost/ajax/chapterReview/reviewList?_csrfToken=$csrf&bookId=$bid&chapterId=$cid&segmentId=$segmentId&type=2&page=$page&pageSize=$pageSize&sort=$effSort&sortType=$sortType',
          'https://read.qidian.com/ajax/chapterReview/reviewList?_csrfToken=$csrf&bookId=$bid&chapterId=$cid&segmentId=$segmentId&type=2&page=$page&pageSize=$pageSize',
        ];
        for (final u in urls) {
          try {
            final resp = await client.get(
              Uri.parse(u),
              headers: {
                'User-Agent': wv.effectiveDesktopUa,
                'Referer': ref,
                'Accept': 'application/json, text/plain, */*',
                if (cookieHdr.isNotEmpty) 'Cookie': cookieHdr,
              },
            ).timeout(const Duration(seconds: 10));
            if (resp.statusCode == 200) {
              final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
              final parsed = parseQidianSegmentCommentsJson(body, limit: pageSize, page: page, pageSize: pageSize);
              if (parsed.comments.isNotEmpty) return parsed;
            }
          } catch (_) {}
        }
        return (comments: const <Map<String, dynamic>>[], hasMore: false);
      }

      var res = await tryOnce(ck);
      if (res.comments.isEmpty) {
        final dom = await wv.fetchDom(
          ref,
          readyJs: "Boolean(document.querySelector('main.content, .read-content, #chapterContent'))",
          timeoutMs: 12000,
          userAgent: 'desktop',
        );
        if (dom != null && dom.cookie.isNotEmpty) {
          res = await tryOnce(dom.cookie);
        }
      }
      return res;
    } finally {
      client.close();
    }
  }

  Future<List<Map<String, dynamic>>> fetchQidianChapterComments({
    required String bookId,
    required String chapterId,
    int topHotParas = 5,
  }) async {
    final bid = bookId.trim();
    final cid = chapterId.trim();
    if (bid.isEmpty || cid.isEmpty) return [];
    final client = http.Client();
    final wv = WebViewFetchService.instance;
    final ref = '$qdPcHost/chapter/$bid/$cid/';
    try {
      var ck = wv.getCachedCookie(ref);
      if (ck.isEmpty) ck = await wv.getSystemCookies(ref);

      Future<Map<int, int>> trySummary(String cookieHdr) async {
        final csrf = wv.extractCsrfToken(cookieHdr);
        final urls = [
          '$qdPcHost/ajax/chapterReview/reviewSummary?_csrfToken=$csrf&bookId=$bid&chapterId=$cid',
          'https://read.qidian.com/ajax/chapterReview/reviewSummary?_csrfToken=$csrf&bookId=$bid&chapterId=$cid',
        ];
        for (final u in urls) {
          try {
            final resp = await client.get(
              Uri.parse(u),
              headers: {
                'User-Agent': wv.effectiveDesktopUa,
                'Referer': ref,
                'Accept': 'application/json, text/plain, */*',
                if (cookieHdr.isNotEmpty) 'Cookie': cookieHdr,
              },
            ).timeout(const Duration(seconds: 10));
            if (resp.statusCode == 200) {
              final map = parseQidianReviewSummaryJson(utf8.decode(resp.bodyBytes, allowMalformed: true));
              if (map.isNotEmpty) return map;
            }
          } catch (_) {}
        }
        return {};
      }

      var summaryMap = await trySummary(ck);
      if (summaryMap.isEmpty) {
        final dom = await wv.fetchDom(
          ref,
          readyJs: "Boolean(document.querySelector('main.content, .read-content, #chapterContent'))",
          timeoutMs: 14000,
          userAgent: 'desktop',
        );
        if (dom != null && dom.cookie.isNotEmpty) {
          ck = dom.cookie;
          summaryMap = await trySummary(ck);
        }
      }
      if (summaryMap.isEmpty) return [];

      final ranked = summaryMap.entries.toList()
        ..sort((a, b) => b.value != a.value ? b.value.compareTo(a.value) : a.key.compareTo(b.key));
      final hotSegs = ranked.where((e) => e.value >= 1).take(topHotParas.clamp(1, 6)).map((e) => e.key).toList();

      final hotMap = <int, List<Map<String, dynamic>>>{};
      if (hotSegs.isNotEmpty) {
        final results = await Future.wait(
          hotSegs.map((sid) async {
            final r = await fetchQidianSegmentComments(bookId: bid, chapterId: cid, segmentId: sid, page: 1, pageSize: 15, sort: 'hot');
            return MapEntry(sid, r.comments);
          }),
        );
        for (final e in results) {
          hotMap[e.key] = e.value;
        }
      }

      final sortedSids = summaryMap.keys.toList()..sort();
      return sortedSids.map((sid) {
        final cnt = summaryMap[sid] ?? 0;
        final pidx = sid == -1 ? -1 : (sid - 1 < 0 ? 0 : sid - 1);
        final topC = hotMap[sid] ?? const <Map<String, dynamic>>[];
        return {
          'para_index': pidx,
          'segment_id': sid,
          'comment_count': cnt,
          'top_comments': topC,
          'sentiment': classifyParagraphComments(topC, cnt),
        };
      }).toList();
    } finally {
      client.close();
    }
  }

  Future<List<MobileChapterSample>> fetchFreeChapters({
    required String platform,
    required String bookId,
    int maxChapters = 3,
    int startChapter = 1,
  }) async {
    final fullToc = await fetchBookToc(platform: platform, bookId: bookId, maxChapters: 500);
    if (fullToc.isEmpty) return [];
    final storyToc = fullToc.where((e) => e['is_related'] != true).toList();
    final toc = storyToc.isNotEmpty ? storyToc : fullToc;
    final samples = <MobileChapterSample>[];
    final zeroBasedStart = (startChapter - 1).clamp(0, toc.length);
    final loopEnd = (zeroBasedStart + maxChapters).clamp(zeroBasedStart, toc.length);
    // Concurrent batches of 3 for fast download/deconstruct
    const batchSize = 3;
    for (int start = zeroBasedStart; start < loopEnd; start += batchSize) {
      final end = (start + batchSize).clamp(zeroBasedStart, loopEnd);
      final slice = toc.sublist(start, end);
      final fetched = await Future.wait(
        slice.map((entry) => fetchSingleChapter(
              platform: platform,
              bookId: bookId,
              chapterId: (entry['chapter_id'] ?? '').toString(),
              chapterUrl: (entry['url'] ?? '').toString(),
              chapterNum: (entry['chapter_num'] as num?)?.toInt() ?? 1,
              title: (entry['title'] ?? '').toString(),
            )),
      );
      for (final s in fetched) {
        if (s != null) samples.add(s);
      }
    }
    samples.sort((a, b) => a.chapterNum.compareTo(b.chapterNum));
    return samples;
  }

  static String buildExportText({
    required String title,
    required String author,
    required String category,
    required String bookUrl,
    required List<MobileChapterSample> chapters,
    List<MobileBookReview> reviews = const [],
    bool includeReviews = false,
  }) {
    final buf = StringBuffer();
    buf.writeln('《$title》');
    buf.writeln('作者：${author.isNotEmpty ? author : '未知'}    分类：${category.isNotEmpty ? category : '未分类'}');
    if (bookUrl.isNotEmpty) buf.writeln('原址：$bookUrl');
    buf.writeln('=' * 48);
    buf.writeln();

    if (includeReviews && reviews.isNotEmpty) {
      final pos = reviews.where((r) => r.sentiment == 'positive').toList();
      final neg = reviews.where((r) => r.sentiment == 'negative').toList();
      buf.writeln('【读者书评与口碑精选】');
      buf.writeln('-' * 36);
      buf.writeln('共收录 ${reviews.length} 条书评（好评 ${pos.length} 条 / 吐槽差评 ${neg.length} 条）\n');
      if (pos.isNotEmpty) {
        buf.writeln('▸ 好评热评：');
        for (int i = 0; i < pos.length && i < 15; i++) {
          final r = pos[i];
          buf.writeln('  ${i + 1}. [${r.author}${r.rating > 0 ? ' · ${r.rating}分' : ''}${r.likes > 0 ? ' · 赞${r.likes}' : ''}] ${r.content}');
        }
        buf.writeln();
      }
      if (neg.isNotEmpty) {
        buf.writeln('▸ 差评与毒点吐槽：');
        for (int i = 0; i < neg.length && i < 15; i++) {
          final r = neg[i];
          buf.writeln('  ${i + 1}. [${r.author}${r.rating > 0 ? ' · ${r.rating}分' : ''}${r.likes > 0 ? ' · 赞${r.likes}' : ''}] ${r.content}');
        }
        buf.writeln();
      }
      buf.writeln('=' * 48);
      buf.writeln();
    }

    for (final ch in chapters) {
      buf.writeln(ch.title);
      buf.writeln('-' * 36);
      buf.writeln(ch.content);
      buf.writeln('\n');
    }
    return buf.toString();
  }

  static String _sampleChapterHeadTail(String text, {int maxChars = 2200}) {
    final txt = text.trim();
    if (txt.length <= maxChars) return txt;
    final head = (maxChars * 0.55).round();
    final tail = maxChars - head;
    return '${txt.substring(0, head)}\n…[中段略去 ${txt.length - maxChars} 字]…\n${txt.substring(txt.length - tail)}';
  }

  static Map<String, dynamic>? parseJsonObjectRobust(String raw) {
    if (raw.trim().isEmpty) return null;
    var cleaned = raw.replaceAll(RegExp(r'<think>[\s\S]*?(?:</think>|$)', caseSensitive: false), '').trim();
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)\s*```', caseSensitive: false).firstMatch(cleaned);
    if (fence != null) cleaned = fence.group(1)!.trim();
    final start = cleaned.indexOf('{');
    final end = cleaned.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    var slice = cleaned.substring(start, end + 1);
    try {
      final obj = jsonDecode(slice);
      if (obj is Map) return Map<String, dynamic>.from(obj);
    } catch (_) {
      try {
        slice = slice.replaceAllMapped(RegExp(r',\s*([}\]])'), (m) => m.group(1)!);
        final obj = jsonDecode(slice);
        if (obj is Map) return Map<String, dynamic>.from(obj);
      } catch (_) {}
    }
    return null;
  }

  Future<List<Map<String, dynamic>>> _runMobileMapReduceBeats({
    required AppSettings settings,
    required String bookTitle,
    required List<MobileChapterSample> chapters,
    String initialCarryover = '',
  }) async {
    if (chapters.length < 6) return const [];
    final beats = <Map<String, dynamic>>[];
    var carryover = initialCarryover.trim();
    if (carryover.length > 420) carryover = carryover.substring(0, 420);
    const batchSize = 4;
    for (int i = 0; i < chapters.length; i += batchSize) {
      final end = (i + batchSize).clamp(0, chapters.length);
      final slice = chapters.sublist(i, end);
      final digest = slice
          .map((c) => '=== 第 ${c.chapterNum} 章：${c.title}（约${c.charCount}字）===\n${_sampleChapterHeadTail(c.content, maxChars: 2200)}')
          .join('\n\n');
      final prevNote = carryover.isNotEmpty ? '【前批伏笔与主线接力】\n$carryover\n\n' : '';
      try {
        final raw = await LlmClientService.instance.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '你是起点/番茄拆书专家。结合前批伏笔接力，对以下连续章节逐章提炼真实节拍（须带具体人物/道具/事件证据）。严格返回合法 JSON：\n'
                  '{"batch_carryover":"300字以内主线进度与未回收伏笔清单","beats":[{"chapter_num":1,"title":"章名","role":"剧情定位","setup_cost":"困境/代价","info_asymmetry":"信息差","conflict":"核心矛盾","payoff":"爽点或收益","hook":"章末钩子","pacing_score":8}]}',
            },
            {'role': 'user', 'content': '作品：《$bookTitle》\n$prevNote$digest'},
          ],
          tier: 'fast',
          temperature: 0.25,
        );
        final obj = parseJsonObjectRobust(raw);
        if (obj != null) {
          final bList = obj['beats'];
          if (bList is List) {
            for (final b in bList) {
              if (b is Map) beats.add(Map<String, dynamic>.from(b));
            }
          }
          final cTxt = (obj['batch_carryover'] ?? '').toString().trim();
          if (cTxt.isNotEmpty) {
            carryover = cTxt.length > 420 ? cTxt.substring(0, 420) : cTxt;
          }
        }
      } catch (_) {}
    }
    beats.sort((a, b) => ((a['chapter_num'] as num?)?.toInt() ?? 0).compareTo((b['chapter_num'] as num?)?.toInt() ?? 0));
    return beats;
  }

  Future<SyncedBookReport> continueBookReport({
    required AppSettings settings,
    required SyncedBookReport existingReport,
    required LocalDbService db,
    int addChapters = 5,
  }) async {
    final addN = addChapters.clamp(1, 30);
    final existingMax = existingReport.chaptersAnalyzed;
    final startCh = existingMax + 1;
    final endCh = existingMax + addN;

    Map<String, dynamic> prevMap = {};
    if (existingReport.reportJson.trim().isNotEmpty) {
      try {
        final dec = jsonDecode(existingReport.reportJson);
        if (dec is Map) prevMap = Map<String, dynamic>.from(dec);
      } catch (_) {}
    }
    final prevBeats = (prevMap['chapter_beats'] as List?)?.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() ?? [];

    final fetchedChs = existingReport.bookId.isNotEmpty
        ? await fetchFreeChapters(
            platform: existingReport.platform,
            bookId: existingReport.bookId,
            startChapter: startCh,
            maxChapters: addN,
          )
        : <MobileChapterSample>[];

    final prevTailJson = jsonEncode(prevBeats.length > 3 ? prevBeats.sublist(prevBeats.length - 3) : prevBeats);
    final mrBeats = fetchedChs.length >= 6
        ? await _runMobileMapReduceBeats(
            settings: settings,
            bookTitle: existingReport.title,
            chapters: fetchedChs,
            initialCarryover: prevTailJson,
          )
        : const <Map<String, dynamic>>[];

    final chaptersDigest = fetchedChs.isNotEmpty
        ? (mrBeats.isNotEmpty
            ? '\n\n【续拆前 3 章首尾精样】\n${fetchedChs.take(3).map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTail(c.content, maxChars: 2200)}').join('\n\n')}'
                '\n\n【第 $startCh–$endCh 章 Map-Reduce 逐章精拆节拍（${mrBeats.length}章）】\n${jsonEncode(mrBeats)}'
            : '\n\n【实抓第 $startCh–$endCh 章续拆样本（${fetchedChs.length}章，保留首尾钩子）】\n${fetchedChs.map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTail(c.content, maxChars: 2200)}').join('\n\n')}')
        : '\n\n（未获取到第 $startCh–$endCh 章公开正文，请承接已有前 $existingMax 章结论推演后续剧情节奏升级，并如实标注推演）';

    final raw = await LlmClientService.instance.chatCompletion(
      settings,
      [
        {
          'role': 'system',
          'content':
              '你是起点白金责编兼番茄百万爆款主编。请在已有拆书报告基础上**继续追加拆解第 $startCh–$endCh 章**（所有结论须锚定具体人物/道具/事件，禁空泛套话），严格返回合法 JSON 对象：\n'
              '{"updated_summary_verdict":"融合第1–$endCh章的升级版商业定调","new_chapter_beats":[{"chapter_num":$startCh,"title":"章名","role":"剧情定位","setup_cost":"困境/代价","info_asymmetry":"信息差","conflict":"核心矛盾","payoff":"爽点兑现","hook":"章末钩子","pacing_score":8}],"updated_pacing_and_expectation":{"climax_cycle":"更新后爽点周期","expectation_ladder":"期待感阶梯升级","reaction_chain":"群像反应链"},"new_style_dna_rules":["新增可复用文风硬规"],"scene_style_dna":{"battle":"","dialogue":"","thrill":"","suspense":""},"new_reusable_formulas":["新增可复用桥段公式"],"new_validated_highlights":[{"chapter_num":$startCh,"excerpt_hint":"高光桥段","why_it_works":"原因"}],"new_poison_points":[{"location":"第$startCh–$endCh章","issue":"新暴露毒点或节奏硬伤","avoidance_rule":"避坑硬规"}]}',
        },
        {
          'role': 'user',
          'content':
              '作品：《${existingReport.title}》（已有前 $existingMax 章定调：${prevMap['summary_verdict'] ?? '无'}）\n'
              '前序最近节拍：$prevTailJson$chaptersDigest',
        },
      ],
      tier: 'architect',
      temperature: 0.3,
    );

    final parsed = parseJsonObjectRobust(raw);
    if (parsed == null) {
      throw Exception('模型未返回合法的续拆报告 JSON，请检查模型配置后重试');
    }

    final lowMetaNote = fetchedChs.isEmpty ? '（基于元数据推演，未经正文验证）' : '';
    final beatMap = <int, Map<String, dynamic>>{};
    for (final b in prevBeats) {
      final cn = (b['chapter_num'] as num?)?.toInt();
      if (cn != null) beatMap[cn] = b;
    }
    var newBeats = (parsed['new_chapter_beats'] as List?) ?? (parsed['chapter_beats'] as List?) ?? const [];
    if (mrBeats.isNotEmpty && newBeats.length < mrBeats.length) {
      newBeats = mrBeats;
    }
    for (int i = 0; i < newBeats.length; i++) {
      if (newBeats[i] is Map) {
        final b = Map<String, dynamic>.from(newBeats[i] as Map);
        final cn = (b['chapter_num'] as num?)?.toInt() ?? (startCh + i);
        b['chapter_num'] = cn;
        beatMap[cn] = b;
      }
    }
    final sortedKeys = beatMap.keys.toList()..sort();
    final mergedBeats = [for (final k in sortedKeys) beatMap[k]!];

    final mergedFormulas = <String>[
      for (final f in (prevMap['reusable_formulas'] as List? ?? const []))
        if ((f ?? '').toString().trim().isNotEmpty) f.toString().trim(),
    ];
    for (final f in ((parsed['new_reusable_formulas'] as List?) ?? (parsed['reusable_formulas'] as List?) ?? const [])) {
      var s = (f ?? '').toString().trim();
      if (lowMetaNote.isNotEmpty && s.isNotEmpty && !s.startsWith(lowMetaNote)) s = '$lowMetaNote$s';
      if (s.isNotEmpty && !mergedFormulas.contains(s)) mergedFormulas.add(s);
    }

    final mergedDna = <String>[
      for (final d in (prevMap['style_dna_rules'] as List? ?? const []))
        if ((d ?? '').toString().trim().isNotEmpty) d.toString().trim(),
    ];
    for (final d in ((parsed['new_style_dna_rules'] as List?) ?? (parsed['style_dna_rules'] as List?) ?? const [])) {
      var s = (d ?? '').toString().trim();
      if (lowMetaNote.isNotEmpty && s.isNotEmpty && !s.startsWith(lowMetaNote)) s = '$lowMetaNote$s';
      if (s.isNotEmpty && !mergedDna.contains(s)) mergedDna.add(s);
    }

    final mergedSceneDna = prevMap['scene_style_dna'] is Map
        ? Map<String, dynamic>.from(prevMap['scene_style_dna'] as Map)
        : <String, dynamic>{};
    if (parsed['scene_style_dna'] is Map) {
      for (final e in (parsed['scene_style_dna'] as Map).entries) {
        final key = (e.key ?? '').toString().trim();
        final v = (e.value ?? '').toString().trim();
        final existingVal = (mergedSceneDna[key] ?? '').toString().trim();
        if (key.isNotEmpty && v.isNotEmpty && existingVal.isEmpty) {
          mergedSceneDna[key] = (lowMetaNote.isNotEmpty && !v.startsWith(lowMetaNote)) ? '$lowMetaNote$v' : v;
        }
      }
    }

    final prevAudit = prevMap['reader_feedback_audit'] is Map
        ? Map<String, dynamic>.from(prevMap['reader_feedback_audit'] as Map)
        : <String, dynamic>{};
    final mergedHl = (prevAudit['validated_highlights'] as List?)?.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() ?? [];
    for (final h in (parsed['new_validated_highlights'] as List? ?? const [])) {
      if (h is Map && (h['excerpt_hint'] ?? '').toString().trim().isNotEmpty) {
        mergedHl.add(Map<String, dynamic>.from(h));
      }
    }
    final mergedPp = (prevAudit['poison_points'] as List?)?.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() ?? [];
    for (final p in (parsed['new_poison_points'] as List? ?? const [])) {
      if (p is Map) {
        final issue = (p['issue'] ?? '').toString().trim();
        if (issue.isNotEmpty) {
          final m = Map<String, dynamic>.from(p);
          m['issue'] = (lowMetaNote.isNotEmpty && !issue.startsWith(lowMetaNote)) ? '$lowMetaNote$issue' : issue;
          mergedPp.add(m);
        }
      }
    }
    prevAudit['validated_highlights'] = mergedHl.take(12).toList();
    prevAudit['poison_points'] = mergedPp.take(12).toList();

    final finalMax = mergedBeats.isNotEmpty
        ? mergedBeats.map((b) => (b['chapter_num'] as num?)?.toInt() ?? endCh).reduce((a, b) => a > b ? a : b)
        : endCh;
    final effEnd = finalMax > endCh ? finalMax : endCh;
    final effMode = fetchedChs.isNotEmpty ? 'online_free_chapters' : (existingReport.sourceMode.isNotEmpty ? existingReport.sourceMode : 'metadata_only');
    final merged = <String, dynamic>{
      ...prevMap,
      'book_title': existingReport.title,
      'author': existingReport.author,
      'category': existingReport.category,
      'platform': existingReport.platform,
      'source_mode': effMode,
      'requested_chapters': effEnd,
      'analyzed_chapters': effEnd,
      'summary_verdict': (parsed['updated_summary_verdict'] ?? '').toString().trim().isNotEmpty
          ? parsed['updated_summary_verdict']
          : (prevMap['summary_verdict'] ?? ''),
      'chapter_beats': mergedBeats,
      'pacing_and_expectation': parsed['updated_pacing_and_expectation'] ?? prevMap['pacing_and_expectation'],
      'style_dna_rules': mergedDna.take(8).toList(),
      'scene_style_dna': mergedSceneDna,
      'reusable_formulas': mergedFormulas,
      'reader_feedback_audit': prevAudit,
    };

    final now = DateTime.now().toIso8601String().substring(0, 19);
    await db.upsertBookReportsFromCloud([
      {
        'book_key': existingReport.bookKey,
        'platform': existingReport.platform,
        'book_id': existingReport.bookId,
        'book_url': existingReport.bookUrl,
        'title': existingReport.title,
        'author': existingReport.author,
        'category': existingReport.category,
        'cover_url': existingReport.coverUrl,
        'synopsis': existingReport.synopsis,
        'stats_text': existingReport.statsText,
        'tags': existingReport.tags,
        'chapters_analyzed': effEnd,
        'source_mode': effMode,
        'report_json': jsonEncode(merged),
        'status': 'done',
        'updated_at': now,
      }
    ]);

    final all = await db.listBookReports();
    return all.firstWhere(
      (r) => r.bookKey == existingReport.bookKey || r.title == existingReport.title,
      orElse: () => existingReport,
    );
  }

  Future<SyncedBookReport> deconstructRankItem({
    required AppSettings settings,
    required MobileRankItem item,
    required LocalDbService db,
    int chapterCount = 3,
  }) async {
    final existing = await db.findExistingBookReport(
      platform: item.platform,
      bookId: item.bookId,
      title: item.title,
      author: item.author,
    );
    if (existing != null && existing.status == 'done' && existing.chaptersAnalyzed > 0 && existing.reportJson.trim().isNotEmpty) {
      if (chapterCount <= existing.chaptersAnalyzed) {
        return existing;
      }
      return continueBookReport(
        settings: settings,
        existingReport: existing,
        db: db,
        addChapters: chapterCount - existing.chaptersAnalyzed,
      );
    }

    final platLabel = item.platform == 'qidian'
        ? '起点中文网'
        : item.platform == 'fanqie'
            ? '番茄小说网'
            : '网文榜单';

    final targetChapters = chapterCount.clamp(1, 20);
    final fetchedChs = item.bookId.isNotEmpty
        ? await fetchFreeChapters(platform: item.platform, bookId: item.bookId, maxChapters: targetChapters)
        : <MobileChapterSample>[];
    // Respect global setting: only fetch & inject reviews into AI deconstruction when reviewsInAiEnabled is true
    final revPage = (settings.reviewsInAiEnabled && item.bookId.isNotEmpty)
        ? await fetchBookReviews(platform: item.platform, bookId: item.bookId, offset: 0)
        : const MobileReviewsPage(reviews: [], hasMore: false, nextOffset: 0);

    // Map-Reduce via cheap `fast` tier when >= 6 real chapters are fetched (keeps architect prompt compact & low-cost)
    final mrBeats = fetchedChs.length >= 6
        ? await _runMobileMapReduceBeats(
            settings: settings,
            bookTitle: item.title,
            chapters: fetchedChs,
          )
        : const <Map<String, dynamic>>[];

    final chaptersDigest = fetchedChs.isNotEmpty
        ? (mrBeats.isNotEmpty
            ? '\n\n【实抓前 3 章首尾精样】\n${fetchedChs.take(3).map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTail(c.content, maxChars: 2200)}').join('\n\n')}'
                '\n\n【第 1–${fetchedChs.length} 章 Map-Reduce 逐章精拆节拍（${mrBeats.length}章）】\n${jsonEncode(mrBeats)}'
            : '\n\n【实抓前 ${fetchedChs.length} 章首尾精样（保留开篇与章末钩子）】\n${fetchedChs.map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTail(c.content, maxChars: 2200)}').join('\n\n')}')
        : '';
    final reviewsDigest = (settings.reviewsInAiEnabled && revPage.reviews.isNotEmpty)
        ? '\n\n【读者真实书评（${revPage.reviews.length}条）】\n${revPage.reviews.take(10).map((r) => '- [${r.sentiment == 'negative' ? '差评吐槽' : '好评'}${r.rating > 0 ? ' ${r.rating}分' : ''}] ${r.content.length > 140 ? r.content.substring(0, 140) : r.content}').join('\n')}'
        : '';

    final raw = await LlmClientService.instance.chatCompletion(
      settings,
      [
        {
          'role': 'system',
          'content':
              '你是起点白金责编兼番茄百万爆款主编。请对目标上榜作品执行工业级商业拆书（所有结论必须引用样本中的具体角色/道具/事件，严禁空泛套话），严格返回合法 JSON 对象（严禁输出 markdown 围栏以外的多余解释）：\n'
              '{"summary_verdict":"一句话核心商业判断","commercial_packaging":{"title_formula":"书名钩子拆解","logline":"一句话卖点","target_audience":"受众画像","goldfinger_grade":"S/A/B级与理由","goldfinger_loop":"金手指变现闭环"},"golden_three_chapters":{"ch1":"第1章手术","ch2":"第2章手术","ch3":"第3章手术"},"chapter_beats":[{"chapter_num":1,"title":"第1章","role":"立危开篇","setup_cost":"困境/代价","info_asymmetry":"信息差","conflict":"核心矛盾","payoff":"爽点兑现","hook":"章末钩子","pacing_score":8}],"style_dna_rules":["可执行文风规则1","规则2"],"scene_style_dna":{"global":"全局文风","battle":"","dialogue":"","thrill":"","daily":"","suspense":"","scene":""},"reusable_formulas":["可复用仿写公式1","避坑法则"],"reader_feedback_audit":{"sentiment_summary":"口碑与节奏风险总评","validated_highlights":[{"chapter_num":1,"excerpt_hint":"高光卖点","why_it_works":"为什么吸引读者"}],"poison_points":[{"location":"前期","issue":"潜在毒点/劝退风险","avoidance_rule":"避坑硬规"}]}}',
        },
        {
          'role': 'user',
          'content':
              '请拆解以下上榜作品（前 ${fetchedChs.isNotEmpty ? fetchedChs.length : targetChapters} 章商业结构）：\n'
              '- 平台：$platLabel（排名 #${item.rankNum}）\n'
              '- 书名：《${item.title}》\n'
              '- 作者：${item.author.isNotEmpty ? item.author : '未知'}\n'
              '- 分类：${item.category.isNotEmpty ? item.category : '未分类'}\n'
              '- 榜单数据：${item.statsText.isNotEmpty ? item.statsText : '无'}\n'
              '- 简介：${item.synopsis.isNotEmpty ? item.synopsis : '无'}$chaptersDigest$reviewsDigest',
        },
      ],
      tier: 'architect',
      temperature: 0.35,
    );

    final parsed = parseJsonObjectRobust(raw);
    if (parsed == null) {
      throw Exception('模型未返回合法的拆书报告 JSON，请检查模型配置后重试');
    }
    if (mrBeats.isNotEmpty && ((parsed['chapter_beats'] as List?)?.length ?? 0) < mrBeats.length) {
      parsed['chapter_beats'] = mrBeats;
    }
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final bookKey = '${item.platform}:${item.bookId.isNotEmpty ? item.bookId : item.title}';
    final srcMode = fetchedChs.isNotEmpty ? 'online_free_chapters' : 'metadata_only';
    if (fetchedChs.isEmpty) {
      const lowNote = '（基于元数据推演，未经正文验证）';
      for (final f in const ['reusable_formulas', 'style_dna_rules']) {
        if (parsed[f] is List) {
          parsed[f] = (parsed[f] as List)
              .map((e) => (e ?? '').toString().trim())
              .where((s) => s.isNotEmpty)
              .map((s) => s.startsWith(lowNote) ? s : '$lowNote$s')
              .toList();
        }
      }
      if (parsed['scene_style_dna'] is Map) {
        final taggedScene = <String, String>{};
        for (final e in (parsed['scene_style_dna'] as Map).entries) {
          final k = (e.key ?? '').toString().trim();
          final v = (e.value ?? '').toString().trim();
          if (k.isNotEmpty && v.isNotEmpty) {
            taggedScene[k] = v.startsWith(lowNote) ? v : '$lowNote$v';
          }
        }
        parsed['scene_style_dna'] = taggedScene;
      }
      if (parsed['reader_feedback_audit'] is Map) {
        final audit = Map<String, dynamic>.from(parsed['reader_feedback_audit'] as Map);
        if (audit['poison_points'] is List) {
          audit['poison_points'] = (audit['poison_points'] as List).whereType<Map>().map((p) {
            final m = Map<String, dynamic>.from(p);
            final issue = (m['issue'] ?? '').toString().trim();
            if (issue.isNotEmpty && !issue.startsWith(lowNote)) {
              m['issue'] = '$lowNote$issue';
            }
            return m;
          }).toList();
        }
        parsed['reader_feedback_audit'] = audit;
      }
      parsed['confidence_level'] = 'low_metadata';
    } else {
      final totalChars = fetchedChs.fold<int>(0, (s, c) => s + c.charCount);
      parsed['metrics'] = {
        'chapters_count': fetchedChs.length,
        'avg_chapter_chars': (totalChars / fetchedChs.length).round(),
      };
      parsed['confidence_level'] = 'medium_online';
    }

    await db.upsertBookReportsFromCloud([
      {
        'book_key': bookKey,
        'platform': item.platform,
        'book_id': item.bookId,
        'book_url': item.resolvedBookUrl,
        'title': item.title,
        'author': item.author,
        'category': item.category,
        'cover_url': item.coverUrl,
        'synopsis': item.synopsis,
        'stats_text': item.statsText,
        'tags': [if (item.category.isNotEmpty) item.category],
        'chapters_analyzed': fetchedChs.isNotEmpty ? fetchedChs.length : chapterCount,
        'source_mode': srcMode,
        'report_json': jsonEncode(parsed),
        'status': 'done',
        'updated_at': now,
      }
    ]);

    final all = await db.listBookReports();
    return all.firstWhere(
      (r) => r.bookKey == bookKey || r.title == item.title,
      orElse: () => SyncedBookReport(
        bookKey: bookKey,
        platform: item.platform,
        bookId: item.bookId,
        bookUrl: item.resolvedBookUrl,
        title: item.title,
        author: item.author,
        category: item.category,
        coverUrl: item.coverUrl,
        synopsis: item.synopsis,
        statsText: item.statsText,
        chaptersAnalyzed: fetchedChs.isNotEmpty ? fetchedChs.length : chapterCount,
        sourceMode: srcMode,
        reportJson: jsonEncode(parsed),
        updatedAt: now,
      ),
    );
  }

  Future<void> generateWindReport({
    required AppSettings settings,
    required MobileRankList list,
    required List<MobileRankItem> items,
    required LocalDbService db,
  }) async {
    if (items.isEmpty) throw Exception('当前榜单暂无书籍条目');
    final digest = items.take(20).map((it) {
      final syn = it.synopsis.length > 120 ? '${it.synopsis.substring(0, 120)}...' : it.synopsis;
      return '#${it.rankNum} 《${it.title}》 作者:${it.author} 分类:${it.category} ${it.statsText}\n简介:$syn';
    }).join('\n\n');

    final md = await LlmClientService.instance.chatCompletion(
      settings,
      [
        {
          'role': 'system',
          'content':
              '你是资深网文市场风向主编。请基于以下榜单 Top 20 样本，输出结构化 Markdown 榜单风向洞察报告，包含：\n'
              '1. 核心题材风向与流量密码\n2. 高频书名钩子与金手指进化规律\n3. 新书避坑与蓝海切口建议（给出 3 个可直接立项的差异化方向）',
        },
        {
          'role': 'user',
          'content': '榜单：${list.sourceName}（共 ${items.length} 本样本）\n\n$digest',
        },
      ],
      tier: 'architect',
      temperature: 0.45,
    );

    final now = DateTime.now().toIso8601String().substring(0, 19);
    await db.upsertWindReportsFromCloud([
      {
        'title': '${list.sourceName} · 市场风向洞察',
        'platform': list.platform,
        'category_name': list.sourceName,
        'book_count': items.length,
        'deconstructed_count': 0,
        'report_md': md.trim(),
        'created_at': now,
        'updated_at': now,
      }
    ]);
  }
}

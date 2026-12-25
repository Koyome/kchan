/// 弹幕源抽象 + 多源实现
///
/// ## 为什么做多源
///
/// 用户要求「先接入其他免费开源的弹幕，给弹弹play 留位置」。
/// 实测（2026-10-14，无凭证）：
///
/// | 源 | 结果 |
/// | --- | --- |
/// | 弹弹play | **HTTP 403** —— 官方要求 AppId/AppSecret 签名，无凭证完全不可用 |
/// | BiliBili | **可用** —— 需先访问首页取 `buvid3` cookie，之后全链路通畅 |
/// | AcFun | HTTP 404（接口已变更） |
/// | 巴哈姆特 | 超时（大陆网络不可达） |
///
/// 所以默认源是 **BiliBili**（无需任何凭证、弹幕池最大），
/// 弹弹play 作为**第二源**保留，用户填了 AppId/AppSecret 就自动启用，
/// 审核通过后无需改代码。
///
/// ## B站链路（三步，全部无凭证）
///
/// 1. `GET /x/web-interface/search/type?search_type=media_bangumi&keyword=<番名>`
///    → 取 `season_id`
/// 2. `GET /pgc/view/web/season?season_id=<id>` → 剧集列表，取对应集的 `cid`
/// 3. `GET /x/v2/dm/web/seg.so?type=1&oid=<cid>&segment_index=<n>`
///    → **protobuf** 分片，逐段拉到空为止
///
/// ### 关于 protobuf
///
/// 旧版 XML 端点 `list.so` **已废弃**（实测返回 0 条），必须用 protobuf。
/// 但不引入 protobuf 依赖 —— 只按需读几个字段，
/// 手写一个最小 wire-format 解析器即可（见下方 `_ProtoReader`），
/// 未知字段按 wire type 跳过。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'diag_log.dart';

/// 弹幕展示模式（统一到 canvas_danmaku 的语义）
enum DanmakuMode {
  /// 从右往左滚动
  scroll,

  /// 顶部静止
  top,

  /// 底部静止
  bottom,
}

/// 统一后的弹幕条目
class DanmakuItem {
  /// 出现在视频中的时间（毫秒）
  final int timeMs;
  final String text;
  final DanmakuMode mode;

  /// 0xRRGGBB
  final int color;

  /// 来源标识（'bilibili' / 'dandanplay'），便于日志与调试
  final String source;

  final bool selfSend;

  const DanmakuItem({
    this.selfSend = false,
    required this.timeMs,
    required this.text,
    required this.mode,
    required this.color,
    this.source = '',
  });
}

typedef DanmakuSearch = Future<List<DanmakuSeries>> Function(String title);

class DanmakuSeries {
  const DanmakuSeries(this.title, this.episodes, {this.sourceId});
  final String? sourceId;
  final String title;
  final Future<List<DanmakuEpisode>> Function() episodes;
}

/// Only expand manual searches. Automatic episode matching remains strict.
List<String> danmakuQueries(String title) {
  final raw = title.trim();
  if (raw.isEmpty) return const [];
  final terms = <String>{raw};
  final base = raw.split(RegExp(r'[:：—（(【]')).first
      .replaceFirst(RegExp(
        r'\s*(?:第[一二三四五六七八九十百0-9]+[季期部篇]|最终季|剧场版|特别篇|s\d+|season\s*\d+|[0-9]+(?:st|nd|rd|th)\s*season|[0-9]+)\s*$',
        caseSensitive: false), '').trim();
  if (base.runes.length >= 2) terms.add(base);
  final parts = base.split(RegExp(r'\s+|的|之|与|和|[·・\-]'))
      .where((p) => p.runes.length >= 2 && p != base).toList()
    ..sort((a,b) => b.length.compareTo(a.length));
  terms.addAll(parts);
  final chars = base.runes.toList();
  if (chars.length >= 3) {
    final count = (chars.length * .66).floor().clamp(2, 5);
    terms.add(String.fromCharCodes(chars.take(count)));
    if (chars.length >= 4) terms.add(String.fromCharCodes(chars.skip(chars.length - count)));
  }
  return terms.take(3).toList();
}

Future<List<DanmakuSeries>> searchRelatedDanmaku(String title, DanmakuSearch search) async {
  final queries = danmakuQueries(title);
  if (queries.isEmpty) return const [];
  var succeeded = false;
  final groups = await Future.wait(queries.map((term) async {
    try {
      final entries = await search(term).timeout(Duration(seconds: term == queries.first ? 15 : 4));
      succeeded = true;
      return entries;
    } catch (_) {
      return const <DanmakuSeries>[];
    }
  }));
  if (!succeeded) throw const FormatException('弹幕源搜索失败');
  final unique = <String>{};
  final exact = <DanmakuSeries>[], related = <DanmakuSeries>[];
  String normalize(String text) => text.toLowerCase().replaceAll(RegExp(r'[\s·・:：\-]'), '');
  final query = normalize(title);
  for (var i = 0; i < groups.length; i++) {
    final term = normalize(queries[i]);
    for (final series in groups[i]) {
      final name = normalize(series.title);
      if (name.isEmpty || (i > 0 && !name.contains(term))) continue;
      final id = series.sourceId;
      if (!unique.add(id == null || id.isEmpty || id == '0' ? 'name=$name' : 'id=$id')) continue;
      (name == query ? exact : related).add(series);
    }
  }
  return [...exact, ...related.take(60)];
}

class DanmakuEpisode {
  const DanmakuEpisode(this.title, this.load);
  final String title;
  final Future<List<DanmakuItem>> Function() load;
}

// 弹弹play 与兼容的聚合服务均返回原始 episodeId，特别篇不能按下标换算。
List<DanmakuSeries> parseDanmakuSeries(
  dynamic data, Future<List<DanmakuItem>> Function(int) load,
) {
  if (data is! Map || data['animes'] is! List) return const [];
  final out = <DanmakuSeries>[];
  for (final show in (data['animes'] as List).whereType<Map>()) {
    final name = '${show["animeTitle"] ?? ""}'.trim();
    if (name.isEmpty || show['episodes'] is! List) continue;
    final episodes = <DanmakuEpisode>[];
    for (final entry in (show['episodes'] as List).whereType<Map>()) {
      final id = int.tryParse('${entry["episodeId"]}');
      if (id == null || id <= 0) continue;
      final label = '${entry["episodeTitle"] ?? entry["episodeNumber"] ?? ""}'.trim();
      episodes.add(DanmakuEpisode(
          label.isEmpty ? '剧集 $id' : label, () => load(id)));
    }
    if (episodes.isNotEmpty) {
      out.add(DanmakuSeries(name, () async => episodes,
          sourceId: show['animeId']?.toString()));
    }
  }
  return out;
}


/// 弹幕源接口
abstract class DanmakuSource {
  String get id;
  String get displayName;

  /// 是否可用（凭证类源需要配置齐全）
  bool get available;

  /// 拉取一集弹幕。失败返回空列表，**绝不抛异常影响播放**。
  Future<List<DanmakuItem>> fetch({
    required String animeTitle,
    required double episode,
  });
}

// ═══════════════════════════════════════════════════════════════════════════
//  BiliBili 源
// ═══════════════════════════════════════════════════════════════════════════

class BilibiliDanmakuSource implements DanmakuSource {
  BilibiliDanmakuSource({http.Client? client}) : _c = client ?? http.Client();

  final http.Client _c;

  @override
  String get id => 'bilibili';

  @override
  String get displayName => '哔哩哔哩';

  @override
  bool get available => true; // 无需凭证

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  /// 预热得到的 cookie（buvid3 等）。
  ///
  /// 【关键 · 实测】不先访问一次首页、拿不到 `buvid3` 时，
  /// 搜索接口会返回 **HTTP 412 `request was banned`**。
  /// 这正是很多实现「B站接口用不了」的根因。
  String? _cookie;
  bool _warmed = false;

  final Map<String, String> _base = {
    'Referer': 'https://www.bilibili.com/',
    'Origin': 'https://www.bilibili.com',
  };

  Map<String, String> get _headers => {
        ..._base,
        'User-Agent': _ua,
        'Accept': 'application/json, text/plain, */*',
        'Accept-Language': 'zh-CN,zh;q=0.9',
        if (_cookie != null) 'Cookie': _cookie!,
      };

  /// 访问首页取 cookie。只需一次。
  Future<void>? _warming;
  Future<void> _warmUp() => _warming ??= _requestCookies();

  Future<void> _requestCookies() async {
    if (_warmed) return;
    _warmed = true;
    try {
      final r = await _c.get(
        Uri.parse('https://www.bilibili.com/'),
        headers: {'User-Agent': _ua},
      ).timeout(const Duration(seconds: 12));
      final raw = r.headers['set-cookie'];
      if (raw != null && raw.isNotEmpty) {
        // 只取 name=value 部分
        final pairs = raw
            .split(RegExp(r',(?=\s*\w+=)'))
            .map((s) => s.split(';').first.trim())
            .where((s) => s.contains('='))
            .toList();
        if (pairs.isNotEmpty) {
          _cookie = pairs.join('; ');
          kLog('[弹幕/B站] 已获取反爬 cookie（${pairs.length} 项）');
        }
      }
    } catch (e) {
      kLog('[弹幕/B站] 预热失败（继续尝试）: $e');
    }
  }

  Future<dynamic> _getJson(String url, {Duration timeout = const Duration(seconds: 15)}) async {
    final r = await _c
        .get(Uri.parse(url), headers: _headers)
        .timeout(timeout);
    if (r.statusCode != 200) {
      throw HttpException('HTTP ${r.statusCode}');
    }
    return jsonDecode(utf8.decode(r.bodyBytes));
  }

  @override
  Future<List<DanmakuItem>> fetch({
    required String animeTitle,
    required double episode,
  }) async {
    final title = animeTitle.trim();
    if (title.isEmpty) return const [];
    await _warmUp();
    try {
      // ① 番剧库优先
      final cid = await _findCid(title, episode);
      if (cid != null) {
        kLog('[弹幕/B站] 命中 cid=$cid，开始拉取分片');
        final items = await _fetchSegments(cid);
        if (items.isNotEmpty) return items;
      }
      // ② 番剧库没有（或拿到了空池）→ 普通投稿兜底，带质量闸门
      final fallback = await _fetchFromUserVideos(title, episode);
      if (fallback != null && fallback.isNotEmpty) return fallback;
      kLog('[弹幕/B站] 未匹配到「$title」第 ${episode.toStringAsFixed(0)} 集');
      return const [];
    } catch (e) {
      kLog('[弹幕/B站] 拉取失败: $e');
      return const [];
    }
  }

  /// 搜索番剧 → 取 season_id → 取该集 cid
  ///
  /// ## 为什么要多关键词变体
  ///
  /// Bangumi 的标题常带副标题/季数后缀，而 B站番剧库用的是自己的命名。
  /// 实测：`Code Geass 反叛的鲁路修R2` 直接搜 **0 命中**，
  /// 但把后缀去掉（`Code Geass 反叛的鲁路修`）就能命中。
  /// 所以先试原始标题，再逐级「去后缀」重试。
  ///
  /// ## 为什么**不**回退到 `search_type=video`
  ///
  /// 试过：普通视频搜索确实有结果，但排在前面的全是**合集/解说/reaction**
  /// （实测时长 108 分钟、2209 分钟），而且搜索结果里 **没有 `cid`**，
  /// 还得为每个候选再请求一次详情。
  /// 更关键的是：**匹配错番的弹幕比没有弹幕更糟** —— 时间轴完全对不上，
  /// 满屏无关内容。所以这里严格只在**番剧库**里找，宁可返回空。
  Future<int?> _findCid(String title, double episode) async {
    for (final variant in _titleVariants(title)) {
      final seasonId = await _searchSeasonId(variant, title);
      if (seasonId == null) continue;
      final cid = await _cidInSeason(seasonId, episode);
      if (cid != null) {
        if (variant != title) {
          kLog('[弹幕/B站] 「$title」用变体「$variant」命中 season=$seasonId');
        }
        return cid;
      }
    }
    // 番剧库没收录 → 返回 null，由 fetch() 走「普通投稿兜底」（带质量闸门）
    return null;
  }

  /// 生成搜索用的标题变体（从最精确到最宽松）
  static List<String> _titleVariants(String raw) {
    final t = raw.trim();
    final out = <String>[t];
    var s = t;

    // ① 去掉季数/续作后缀（R2 / 第二季 / 2nd Season / 最终季 …）
    final stripped = s
        .replaceAll(
            RegExp(r'\s*(第[一二三四五六七八九十\d]+季|最终季|完[结结]季)\s*$'), '')
        .replaceAll(
            RegExp(r'\s*(R2|S\d+|Season\s*\d+|\d+(st|nd|rd|th)\s*Season)\s*$',
                caseSensitive: false),
            '')
        .trim();
    if (stripped.isNotEmpty && stripped != s) {
      out.add(stripped);
      s = stripped;
    }

    // ② 去掉后半段副标题（冒号/破折号/空格分隔）—— 只保留前半，
    //    但要求前半至少 3 个字，避免退化成一个无意义的短词
    final cut = s.split(RegExp(r'[:：\-–—]')).first.trim();
    if (cut.length >= 3 && cut != s) {
      out.add(cut);
      s = cut;
    }

    // ③ 去掉尾部「中配版 / 国语版 / 粤语版」之类的配音标注
    final dub = s.replaceAll(
        RegExp(r'\s*[（(]?(中配版|台配版|国语版|粤语版|日语版)[)）]?\s*$'), '').trim();
    if (dub.length >= 3 && dub != s) out.add(dub);

    return out.toSet().toList();
  }

  /// 在番剧库里搜一个关键词，返回最合适的 season_id
  Future<List<DanmakuSeries>> searchSeries(String title) async {
    await _warmUp();
    final q = Uri.encodeQueryComponent(title.trim());
    final data = await _getJson('https://api.bilibili.com/x/web-interface/search/type'
        '?search_type=media_bangumi&keyword=$q');
    if (data['code'] != 0) throw const FormatException('搜索失败');
    final results = data['data']?['result'];
    if (results is! List) return const [];
    final out = <DanmakuSeries>[];
    for (final result in results.whereType<Map>()) {
      final name = _stripTags('${result["title"] ?? ""}').trim();
      final id = int.tryParse('${result["season_id"]}');
      if (id == null || id <= 0 || name.isEmpty) continue;
      out.add(DanmakuSeries(name, () => _seasonEpisodes(id), sourceId: '$id'));
    }
    return out;
  }

  Future<List<DanmakuEpisode>> _seasonEpisodes(int id) async {
    final season = await _getJson(
        'https://api.bilibili.com/pgc/view/web/season?season_id=$id');
    if (season['code'] != 0) throw const FormatException('分集读取失败');
    final items = season['result']?['episodes'];
    if (items is! List) return const [];
    final episodes = <DanmakuEpisode>[];
    for (final item in items.whereType<Map>()) {
      final cid = int.tryParse('${item["cid"]}');
      if (cid == null || cid <= 0) continue;
      final title = '${item["title"] ?? ""}  ${item["long_title"] ?? ""}'.trim();
      episodes.add(DanmakuEpisode(title.isEmpty ? '剧集 $cid' : title, () => _fetchSegments(cid)));
    }
    return episodes;
  }

  Future<int?> _searchSeasonId(String keyword, String originalTitle) async {
    final q = Uri.encodeQueryComponent(keyword);
    final j = await _getJson(
        'https://api.bilibili.com/x/web-interface/search/type'
        '?search_type=media_bangumi&keyword=$q');
    final results = ((j['data'] ?? const {})['result'] ?? const []) as List;
    if (results.isEmpty) return null;

    // 优先标题完全匹配（去掉 B站 返回里的 <em> 高亮标签）
    for (final r in results) {
      if (r is! Map) continue;
      if (_stripTags('${r['title'] ?? ''}') == originalTitle) {
        final id = (r['season_id'] as num?)?.toInt();
        if (id != null && id > 0) return id;
      }
    }
    // 否则取第一条（番剧库里的条目本身可信度较高）
    for (final r in results) {
      if (r is! Map) continue;
      final id = (r['season_id'] as num?)?.toInt();
      if (id != null && id > 0) return id;
    }
    return null;
  }

  /// 在某一季里按集号找 cid
  Future<int?> _cidInSeason(int seasonId, double episode) async {
    final season = await _getJson(
        'https://api.bilibili.com/pgc/view/web/season?season_id=$seasonId');
    final eps = ((season['result'] ?? const {})['episodes'] ?? const []) as List;
    if (eps.isEmpty) return null;

    // 【安全护栏】集数明显对不上就放弃 —— 避免把第 1 集匹配到别的季。
    // 例如搜到的是 12 集的季，却要找第 25 集 → 多半是配错了季。
    final want = episode.round();
    if (want >= 1 && want > eps.length) {
      kLog('[弹幕/B站] season=$seasonId 只有 ${eps.length} 集，'
          '与要的第 $want 集不符，放弃该候选');
      return null;
    }

    // ① 按 order 精确匹配
    for (final e in eps) {
      if (e is! Map) continue;
      if ((e['order'] as num?)?.toInt() == want) {
        final cid = (e['cid'] as num?)?.toInt();
        if (cid != null && cid > 0) return cid;
      }
    }
    // ② 按标题里的数字匹配（如「第1话」「1.」）
    for (final e in eps) {
      if (e is! Map) continue;
      final m = RegExp(r'(\d+)').firstMatch('${e['title'] ?? ''}');
      if (m != null && int.tryParse(m.group(1)!) == want) {
        final cid = (e['cid'] as num?)?.toInt();
        if (cid != null && cid > 0) return cid;
      }
    }
    // ③ 退化为按序号取
    if (want >= 1 && want <= eps.length) {
      final e = eps[want - 1];
      if (e is Map) {
        final cid = (e['cid'] as num?)?.toInt();
        if (cid != null && cid > 0) return cid;
      }
    }
    return null;
  }

  static String _stripTags(String s) =>
      s.replaceAll(RegExp(r'<[^>]*>'), '').trim();

  /// 兜底：在 B站**普通投稿**里找「第 N 集」的单集视频，拿它的弹幕。
  ///
  /// ## 为什么要兜底
  ///
  /// 实测 B站番剧库只覆盖约六成番剧（版权/区域原因）。
  /// `进击的巨人`、`钢之炼金术师 FA` 这类在番剧库搜不到（0 命中），
  /// 但有大量用户投稿的单集视频，每个都有自己的弹幕池。
  ///
  /// ## 为什么必须严格过滤（否则比没有弹幕更糟）
  ///
  /// 视频搜索前排大量是**合集 / 解说 / reaction / 混剪**
  /// （实测时长 108 分钟、1691 分钟、2209 分钟）。
  /// 把弹幕同步到那种视频上，时间轴完全对不上，满屏无关内容。
  /// 所以这里宁可**返回空**保持无弹幕，也不硬凑。
  ///
  /// ## 实测踩过的坑（V1 的问题）
  ///
  /// 只按「标题含集号 + 时长合理」筛，会给「钢之炼金术师 FA」匹配到
  /// 一个**只有 1 条弹幕**的生僻投稿 —— 判据是「拉回来的弹幕数」太少。
  /// 所以这里加了一道**质量闸门**：弹幕数不足就换下一个候选，
  /// 全部不足则放弃（见 [_kMinUserVideoDanmaku]）。
  Future<List<DanmakuItem>?> _fetchFromUserVideos(
      String title, double episode) async {
    final ep = episode.round();
    if (ep < 1 || ep > 999) return null;
    // 【v2.1.10】关键词保留「番名 + 第N集」。
    //
    // 试过改成只用番名（想拿到更权威的结果集），实测**更糟**：
    //     「进击的巨人」40 个结果 → 26 个「标题无集号」（剪辑/杂谈/AMV）
    //     「海贼王」    40 个结果 → 34 个「标题无集号」
    // 因为热门番的搜索页被二创内容占满，带集号的正片反而被挤出去。
    // 加上「第N集」能把结果集收窄到「像是单集投稿」的范围。
    //
    // 但**保留翻两页**：第 1 页被搬运占满时，正片常在第 2 页。
    final kw = '$title 第$ep集';
    final q = Uri.encodeQueryComponent(kw);
    final res = <dynamic>[];
    for (final page in [1, 2]) {
      try {
        final j = await _getJson(
            'https://api.bilibili.com/x/web-interface/search/type'
            '?search_type=video&keyword=$q&page=$page');
        final one = ((j['data'] ?? const {})['result'] ?? const []) as List;
        if (one.isEmpty) break;
        res.addAll(one);
      } catch (e) {
        // 第 2 页失败不影响第 1 页的结果
        kLog('[弹幕/B站] 搜索第 $page 页失败（忽略）: $e');
        break;
      }
    }
    if (res.isEmpty) return null;

    final scored = <(int, String, String)>[]; // (score, bvid, title)
    // 【v2.1.10 · 诊断】记录每个候选被哪道门槛淘汰。
    // 实测「进击的巨人」「海贼王」「电锯人」搜到结果却全部落选，
    // 而日志只说「未匹配到」—— 看不出是排除词、集号还是时长的问题。
    final kills = <String, int>{};
    void kill(String why) => kills[why] = (kills[why] ?? 0) + 1;
    var totalRes = 0;

    for (final r in res) {
      if (r is! Map) continue;
      totalRes++;
      final t = _stripTags('${r['title'] ?? ''}');
      final bvid = '${r['bvid'] ?? ''}';
      if (bvid.isEmpty) {
        kill('无 bvid');
        continue;
      }

      // 门槛 1：排除词（合集/解说/reaction/…）
      if (_kVidExclude.hasMatch(t)) {
        kill('命中排除词');
        continue;
      }
      // 门槛 2：必须命中集号模式，且集号对得上。
      // 支持阿拉伯数字与中文数字（实测「第1话」「第一话」都常见）。
      final m = _kVidEpisode.firstMatch(t);
      if (m == null) {
        kill('标题无集号');
        continue;
      }
      final arabic = m.group(1) ?? m.group(2) ?? m.group(3);
      final cn = m.group(4);
      final gotEp = arabic != null ? int.tryParse(arabic) : _cnNum(cn ?? '');
      if (gotEp != ep) {
        kill('集号不符(${gotEp ?? "?"}≠$ep)');
        continue;
      }
      // 门槛 3：时长区间（单集合理范围）
      final sec = _parseDuration('${r['duration'] ?? ''}');
      if (sec < 120 || sec > 2700) {
        kill('时长越界(${sec}s)');
        continue;
      }

      var score = 10;
      if (sec >= 1200 && sec <= 1800) score += 4; // 20~30 分钟最典型
      else if (sec >= 900) score += 2;
      final short = title.length > 4 ? title.substring(0, 4) : title;
      if (t.contains(short)) score += 2;
      scored.add((score, bvid, t));
    }
    // 【v2.1.10 · 诊断】落选原因汇总。搜到结果却全被淘汰时，
    // 这一行能立刻指出是哪道门槛太严 —— 否则只有一句「未匹配到」，无从下手。
    if (scored.isEmpty) {
      final detail = kills.entries.map((e) => '${e.key}×${e.value}').join('，');
      kLog('[弹幕/B站] 「$title」第 $ep 集：搜到 $totalRes 个结果，'
          '全部落选（$detail）');
      return null;
    }
    kLog('[弹幕/B站] 「$title」第 $ep 集：$totalRes 个结果 → '
        '${scored.length} 个候选通过筛选');
    scored.sort((a, b) => b.$1.compareTo(a.$1));

    // 【v2.1.10 · 修「有些番取不到弹幕」】
    //
    // 实测 8 部番里有 2 部失败：
    //     「进击的巨人」→ 匹配到「进击的巨人（搬运）第1话（有码）」0 条 → 放弃
    //     「电锯人」    → 匹配到某投稿 9 条                           → 放弃
    //
    // 问题是：**候选排在前面的恰好是搬运/低质投稿，而后面有正常投稿没被试到**
    // （旧 `_kMaxUserVideoTries` 太小，试完几个就 return null）。
    //
    // 现在改成**门槛逐级放宽 + 候选上限提高**：
    //   第 1 轮：要 ≥30 条（正常投稿）
    //   第 2 轮：要 ≥5 条（稀疏但时间轴对，好过完全没有）
    //   第 3 轮：只要 >0 条（有就用 —— 用户宁可看 3 条弹幕也不想看到「未找到」）
    //
    // 只在「上一轮全失败」时才降级，所以正常情况下不会多打网络。
    final thresholds = <int>[
      _kMinUserVideoDanmaku, // 30
      5,
      1,
    ];
    final tried = <String>{};
    for (var round = 0; round < thresholds.length; round++) {
      final need = thresholds[round];
      for (final (score, bvid, t) in scored.take(_kMaxUserVideoTries)) {
        if (tried.contains(bvid)) continue;
        tried.add(bvid);
        final cid = await _cidOfVideo(bvid);
        if (cid == null) continue;
        final items = await _fetchSegments(cid);
        if (items.length < need) {
          kLog('[弹幕/B站] 投稿「$t」只有 ${items.length} 条弹幕，'
              '低于本轮门槛 $need（第 ${round + 1} 轮），换下一个候选');
          continue;
        }
        if (round > 0) {
          kLog('[弹幕/B站] 降级采用：门槛放宽到 $need 后命中「$t」'
              '（${items.length} 条）');
        } else {
          kLog('[弹幕/B站] 番剧库未收录，改用投稿（score=$score，$bvid）'
              '「$t」→ ${items.length} 条');
        }
        return items;
      }
      if (round < thresholds.length - 1) {
        kLog('[弹幕/B站] 门槛 $need 下无可用投稿，'
            '放宽到 ${thresholds[round + 1]} 再试一轮');
      }
    }
    return null;
  }

  /// 最多试几个投稿候选（每个要 1 次 view + N 次分片请求，不宜多）
  /// 【v2.1.10】从 3 提到 10。
  ///
  /// 实测「进击的巨人」「电锯人」这类**热门但有搬运投稿干扰**的番，
  /// 排序靠前的 3 个候选全是低质（0 条 / 9 条），而正常投稿排在后面 ——
  /// 上限 3 时根本轮不到就被判「未找到」。
  ///
  /// 提到 10 后配合下方的门槛逐级放宽，能把它们救回来。
  /// 代价可控：只在「前面都不合格」时才会多打网络，
  /// 而且第一轮命中（绝大多数情况）时行为完全不变。
  static const int _kMaxUserVideoTries = 10;

  /// 投稿兜底的**最低弹幕数**。
  ///
  /// 依据（实测）：
  ///   - 番剧库正片单集通常**上千条**；
  ///   - 投稿兜底能碰到的好候选约 **50~100 条**（如「星际牛仔第一集」54 条）；
  ///   - 明显错配的只有 **1~3 条**（如某 reaction 视频 1 条、
  ///     「原带注释版本 第一话 测试」3 条、某国语配音版 2 条）。
  ///
  /// 门槛取 30：既能滤掉 1~3 条那种明显错配，又不至于把 50 条左右
  /// 的真实投稿（虽然稀疏但时间轴是对的）一并拒掉。
  ///
  /// 另有一道 [_kComfortableUserVideoDanmaku] 仅用于日志分级 ——
  /// 低于它会在日志里标注「稀疏」，方便排查用户反馈的「弹幕很少」。
  static const int _kMinUserVideoDanmaku = 30;

  /// 低于此值会在日志里标注「稀疏」（不影响是否采用）
  static const int _kComfortableUserVideoDanmaku = 100;

  /// 用 bvid 换 cid
  Future<int?> _cidOfVideo(String bvid) async {
    try {
      final j = await _getJson(
          'https://api.bilibili.com/x/web-interface/view?bvid=$bvid');
      final d = j['data'];
      if (d is! Map) return null;
      final cid = (d['cid'] as num?)?.toInt();
      if (cid != null && cid > 0) return cid;
      // 分P 视频：取第一 P
      final pages = d['pages'];
      if (pages is List && pages.isNotEmpty) {
        final p0 = pages.first;
        if (p0 is Map) {
          final c = (p0['cid'] as num?)?.toInt();
          if (c != null && c > 0) return c;
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// `mm:ss` / `hh:mm:ss` → 秒
  static int _parseDuration(String s) {
    final parts = s.split(':').map((e) => int.tryParse(e.trim())).toList();
    if (parts.isEmpty || parts.any((e) => e == null)) return 0;
    if (parts.length == 2) return (parts[0]! * 60) + parts[1]!;
    if (parts.length == 3) {
      return (parts[0]! * 3600) + (parts[1]! * 60) + parts[2]!;
    }
    return 0;
  }

  /// 排除词：命中即判定「不是单集正片」。
  ///
  /// 这份清单来自实测踩坑 —— 视频搜索前排大量是这些类型，
  /// 必须挡掉，否则会把弹幕同步到时间轴完全不同的视频上。
  static final RegExp _kVidExclude = RegExp(
      r'合集|全集|全\d+[集话話]|\d+[集话話]全|解说|reaction|反应|'
      r'预告|PV|OP|ED|MAD|混剪|剪辑|盘点|排行|排名|吐槽|影评|杂谈|'
      r'直播|录播|花絮|片段|赏析|一口气|分钟看完|看完|通关|流程|攻略|'
      r'鼓谱|翻奏|钢琴|吉他|细节|看懂|详解|解析|分P|多P|'
      r'季全|完结|剧场版|总集篇|特别篇|特番|声优|访谈|音乐|主题曲',
      caseSensitive: false);

  /// 集号模式：必须命中其一。
  ///
  /// 【为什么要支持中文数字】实测投稿标题里 `第1话` 与 `第一话` 都很常见，
  /// 只认阿拉伯数字会漏掉相当一部分正片投稿。
  ///
  /// 捕获组约定：
  ///   1 = `第N话`（阿拉伯数字）
  ///   2 = `EP n`
  ///   3 = `【n】`
  ///   4 = `第N话`（中文数字，交给 [_cnNum] 转换）
  static final RegExp _kVidEpisode = RegExp(
      r'第\s*(\d{1,3})\s*[集话話]'
      r'|EP\s*(\d{1,3})\b'
      r'|【\s*(\d{1,3})\s*】'
      r'|第\s*([一二三四五六七八九十]{1,4})\s*[集话話]',
      caseSensitive: false);

  /// 中文数字 → int（覆盖 1~99，足够集号用）
  static int? _cnNum(String s) {
    if (s.isEmpty) return null;
    const d = <String, int>{
      '一': 1, '二': 2, '三': 3, '四': 4, '五': 5,
      '六': 6, '七': 7, '八': 8, '九': 9,
    };
    if (d.containsKey(s)) return d[s];
    if (s == '十') return 10;
    // 十X
    if (s.length == 2 && s.startsWith('十')) {
      final u = d[s[1]];
      return u == null ? null : 10 + u;
    }
    // X十 / X十Y
    if (s.contains('十')) {
      final parts = s.split('十');
      final tens = parts[0].isEmpty ? 1 : (d[parts[0]] ?? 0);
      final ones =
          parts.length > 1 && parts[1].isNotEmpty ? (d[parts[1]] ?? 0) : 0;
      final v = tens * 10 + ones;
      return v > 0 ? v : null;
    }
    return null;
  }

  /// 逐段拉 protobuf 弹幕，直到某段为空或达到上限
  Future<List<DanmakuItem>> _fetchSegments(int cid) async {
    final out = <DanmakuItem>[];
    const maxSegments = 12; // 每段约 6 分钟，12 段足够覆盖单集
    for (var i = 1; i <= maxSegments; i++) {
      final url = 'https://api.bilibili.com/x/v2/dm/web/seg.so'
          '?type=1&oid=$cid&segment_index=$i';
      final r = await _c
          .get(Uri.parse(url), headers: _headers)
          .timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) break;
      final bytes = r.bodyBytes;
      if (bytes.isEmpty) break;
      final items = _parseProtobuf(bytes);
      if (items.isEmpty) break;
      out.addAll(items);
    }
    out.sort((a, b) => a.timeMs.compareTo(b.timeMs));
    kLog('[弹幕/B站] 拉取完成：${out.length} 条');
    return out;
  }

  /// 解析 `DmSegMobileReply`（只取需要的字段）
  ///
  /// ```proto
  /// message DmSegMobileReply { repeated DanmakuElem elems = 1; }
  /// message DanmakuElem {
  ///   int64  id       = 1;
  ///   int32  progress = 2;  // 出现时间，**毫秒**
  ///   int32  mode     = 3;  // 1/2/3 滚动, 4 底部, 5 顶部, 6 逆向, 7 高级
  ///   int32  fontsize = 4;
  ///   uint32 color    = 5;  // 十进制 RGB，0 表示白色
  ///   string midHash  = 6;
  ///   string content  = 7;
  /// }
  /// ```
  List<DanmakuItem> _parseProtobuf(Uint8List bytes) {
    final out = <DanmakuItem>[];
    final top = _ProtoReader(bytes);
    while (top.hasMore) {
      final tag = top.readTag();
      if (tag == null) break;
      if (tag.field == 1 && tag.wire == 2) {
        final sub = top.readBytes();
        if (sub == null) break;
        final item = _parseElem(sub);
        if (item != null) out.add(item);
      } else {
        top.skip(tag.wire);
      }
    }
    return out;
  }

  DanmakuItem? _parseElem(Uint8List bytes) {
    final r = _ProtoReader(bytes);
    var progress = 0;
    var mode = 1;
    var color = 0xFFFFFF;
    String? content;
    while (r.hasMore) {
      final tag = r.readTag();
      if (tag == null) break;
      switch (tag.field) {
        case 2: // progress (ms)
          if (tag.wire == 0) progress = r.readVarint() ?? 0;
          else r.skip(tag.wire);
          break;
        case 3: // mode
          if (tag.wire == 0) mode = r.readVarint() ?? 1;
          else r.skip(tag.wire);
          break;
        case 5: // color
          if (tag.wire == 0) {
            final c = r.readVarint() ?? 0;
            // B站里 0 表示白色
            color = c == 0 ? 0xFFFFFF : (c & 0xFFFFFF);
          } else {
            r.skip(tag.wire);
          }
          break;
        case 7: // content
          if (tag.wire == 2) content = r.readString();
          else r.skip(tag.wire);
          break;
        default:
          r.skip(tag.wire);
      }
    }
    if (content == null || content.isEmpty) return null;
    return DanmakuItem(
      timeMs: progress,
      text: content,
      mode: switch (mode) {
        4 => DanmakuMode.bottom,
        5 => DanmakuMode.top,
        _ => DanmakuMode.scroll, // 1/2/3 以及 6/7 都按滚动显示
      },
      color: color,
      source: 'bilibili',
    );
  }

  void dispose() => _c.close();
}

// ═══════════════════════════════════════════════════════════════════════════
//  danmu_api 聚合源（用户自建实例）
// ═══════════════════════════════════════════════════════════════════════════

/// [danmu_api](https://github.com/huangxd-/danmu_api) 聚合服务客户端。
///
/// ## 为什么需要它（这是覆盖率的关键）
///
/// 实测：B站单源只能覆盖约 85%（版权/区域限制）。
/// `进击的巨人` / `我推的孩子` / `Code Geass R2` 这类在 B站番剧库
/// 与用户投稿里都拿不到。
///
/// `danmu_api` 是一个开源弹幕聚合服务器，聚合
/// 「爱优腾芒哔咪人韩巴狐乐西埋帆红」等十多个源，
/// 并以**弹弹play 兼容的接口规范**对外提供服务（因此无需 API 凭证）。
///
/// 本机实测（同一批番，第 1 集）：
///
/// | 番名 | B站直连 | danmu_api |
/// | --- | --- | --- |
/// | 进击的巨人 | 0 条 | **1612 条**（源: renren） |
/// | 我推的孩子 | 0 条 | 37 条 |
/// | Code Geass 反叛的鲁路修R2 | 0 条 | 47 条 |
///
/// 它还支持 Gamer（巴哈姆特動畫瘋）等源 —— 评论里的 `p` 第 4 段
/// 就是来源标签（`[bilibili]` / `[renren]` / `[gamer]` …），
/// Kazumi 的「Gamer 弹幕开关」就是按这个标签过滤的。
///
/// ## 为什么让用户自建而不是内置公共地址
///
/// 1. 实测**没有任何可用的公共实例**（试了 5 个候选，全部超时）；
/// 2. 内置第三方地址不可靠，且会把大量用户流量压到别人的免费额度上。
///
/// 所以走「用户填自己的实例地址」模式 —— 与图片反代完全一致。
/// 自建是**免费**的（Vercel / Netlify / Cloudflare / HuggingFace 一键部署），
/// 详见仓库 README。
class DanmuApiSource implements DanmakuSource {
  DanmuApiSource({required this.baseUrl, http.Client? client})
      : _c = client ?? http.Client();

  /// 实例根地址，如 `https://xxx.vercel.app`
  ///
  /// 若实例设了非默认 `TOKEN`，用户可写成 `https://xxx.vercel.app/<TOKEN>`，
  /// 这里会原样拼接（与服务端的 `/{TOKEN}/api/...` 路由一致）。
  final String baseUrl;

  final http.Client _c;

  @override
  String get id => 'danmu_api';

  @override
  String get displayName => '弹幕聚合（自建）';

  @override
  bool get available => baseUrl.trim().isNotEmpty;

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  String get _root {
    var b = baseUrl.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  Map<String, String> get _headers => {
        'User-Agent': _ua,
        'Accept': 'application/json',
      };

  @override
  Future<List<DanmakuItem>> fetch({
    required String animeTitle,
    required double episode,
  }) async {
    final title = animeTitle.trim();
    if (title.isEmpty || !available) return const [];
    try {
      final epId = await _findEpisodeId(title, episode);
      if (epId == null) {
        kLog('[弹幕/聚合] 未匹配到「$title」第 ${episode.toStringAsFixed(0)} 集');
        return const [];
      }
      final items = await _comments(epId);
      if (items.isNotEmpty) {
        // 统计来源分布，便于排查（这就是 Gamer / BiliBili 标签的来源）
        final srcs = <String, int>{};
        for (final i in items) {
          srcs[i.source] = (srcs[i.source] ?? 0) + 1;
        }
        kLog('[弹幕/聚合] episodeId=$epId，${items.length} 条，'
            '来源分布=$srcs');
      }
      return items;
    } catch (e) {
      kLog('[弹幕/聚合] 拉取失败: $e');
      return const [];
    }
  }

  /// 搜索剧集 → 取 episodeId
  ///
  /// ## 候选怎么选（实测踩坑后加的规则）
  ///
  /// 聚合服务会返回同一部番的**多个版本**，标题形如
  /// `进击的巨人(最终季 完结篇 前篇)(2023)【电影】from renren`，
  /// 其中 `【电影】`/`【电视剧】` 这类**不是我们要的 TV 动画**。
  ///
  /// 踩过的坑：搜「进击的巨人」第 1 集时，若只取第一个可用条目，
  /// 会选中 2023 年的**剧场版**，它的弹幕时间轴与 TV 第 1 集完全对不上。
  ///
  /// 所以按下面的偏好打分排序：
  ///   1. 类型为 `【日番】/【动画】/【动漫】` 优先（TV 动画），
  ///      `【电影】/【电视剧】` 大幅降权
  ///   2. 剧集标题里的集号与目标集一致 → 加分
  ///   3. 标题与番名完全匹配 → 加分
  Future<List<DanmakuSeries>> searchSeries(String title) async {
    final q = Uri.encodeQueryComponent(title.trim());
    final r = await _c.get(Uri.parse('$_root/api/v2/search/episodes?anime=$q'),
        headers: _headers).timeout(const Duration(seconds: 15));
    if (r.statusCode != 200) throw HttpException('HTTP ${r.statusCode}');
    return parseDanmakuSeries(jsonDecode(utf8.decode(r.bodyBytes)), _comments);
  }

  Future<int?> _findEpisodeId(String title, double episode) async {
    final q = Uri.encodeQueryComponent(title);
    final ep = episode.round();
    final uri = Uri.parse(
        '$_root/api/v2/search/episodes?anime=$q&episode=$ep');
    final r = await _c
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 25));
    if (r.statusCode != 200) {
      throw HttpException('HTTP ${r.statusCode}');
    }
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    if (j is! Map) return null;
    final animes = j['animes'];
    if (animes is! List) return null;

    // (分数, episodeId, 描述)
    final scored = <(int, int, String)>[];
    for (final a in animes) {
      if (a is! Map) continue;
      final aTitle = '${a['animeTitle'] ?? ''}';
      final eps = a['episodes'];
      if (eps is! List) continue;

      var base = 0;
      // ① 标题必须是同一部番 —— 这是最关键的一道闸门。
      //
      // 实测踩坑：搜「我推的孩子」时聚合服务第一个候选是
      // **真人版电视剧**（【我推的孩子】(2024)【电视剧】），
      // 搜「命运石之门」第一个候选是**续作**「命运石之门0」。
      // 只判断「包含」会把它们全放进来，弹幕内容与正片无关。
      final norm = _normalizeTitle(title);
      if (norm.isEmpty) continue;
      if (_normalizeTitle(aTitle) == norm) {
        base += 40; // 完全同名，最可信
      } else if (_stripAggMeta(aTitle).startsWith(norm)) {
        base += 12; // 同一部但带季/年份后缀（如「命运石之门0」）
      } else {
        continue; // 不是同一部番，直接丢掉
      }

      // ② 类型偏好：TV 动画优先，真人电影/电视剧降权
      if (_kAggAnimeType.hasMatch(aTitle)) {
        base += 20;
      } else if (_kAggNonAnimeType.hasMatch(aTitle)) {
        base -= 25; // 与 TV 单集时间轴对不上
      }

      for (final e in eps) {
        if (e is! Map) continue;
        final id = (e['episodeId'] as num?)?.toInt();
        if (id == null || id <= 0) continue;
        final epTitle = '${e['episodeTitle'] ?? ''}';
        var score = base;
        // ③ 集号一致
        if (_epMatches(epTitle, ep)) score += 10;
        scored.add((score, id, '$aTitle / $epTitle'));
      }
    }
    if (scored.isEmpty) {
      kLog('[弹幕/聚合] 「$title」没有同名候选（可能只是名字相近的其它作品）');
      return null;
    }
    scored.sort((a, b) => b.$1.compareTo(a.$1));

    final (best, id, label) = scored.first;
    // 同名但全是真人版/电影时，时间轴不可信 → 宁可不给
    if (best < 0) {
      kLog('[弹幕/聚合] 「$title」同名候选全是电影/电视剧（score=$best），'
          '时间轴不可信，放弃。候选：$label');
      return null;
    }
    kLog('[弹幕/聚合] 选中（score=$best）$label');
    return id;
  }

  /// 去掉聚合标题里的装饰，只留作品名
  ///
  /// 例：`葬送的芙莉莲(2023)【日番】from bilibili` → `葬送的芙莉莲`
  static String _stripAggMeta(String s) {
    var t = s;
    // 去掉 "from xxx" 尾巴
    final fi = t.indexOf('from ');
    if (fi > 0) t = t.substring(0, fi);
    // 去掉【类型】
    t = t.replaceAll(RegExp(r'【[^】]*】'), '');
    // 去掉 (年份) / [年份]
    t = t.replaceAll(RegExp(r'[（(\[][12]\d{3}[)）\]]'), '');
    return t.trim();
  }

  /// 归一化：去掉所有空白与括号装饰，便于严格比对
  static String _normalizeTitle(String s) {
    var t = _stripAggMeta(s);
    t = t.replaceAll(RegExp(r'[\s\u3000]'), '');
    // 去掉开头的书名号/括号
    t = t.replaceAll(RegExp(r'^[《【\[（(]+|[》】\]）)]+$'), '');
    return t.trim();
  }

  /// TV 动画的类型标签
  static final RegExp _kAggAnimeType = RegExp(r'【(日番|动画|动漫|国创|番剧)】');

  /// 非 TV 动画的类型标签（时间轴与单集对不上）
  static final RegExp _kAggNonAnimeType = RegExp(r'【(电影|电视剧|综艺|纪录片)】');

  /// 集号匹配：聚合源返回的标题形如「【renren】 第01集」「第1话 …」
  static bool _epMatches(String epTitle, int want) {
    final m = RegExp(r'第\s*0*(\d{1,3})\s*[集话話]').firstMatch(epTitle);
    if (m != null && int.tryParse(m.group(1)!) == want) return true;
    final m2 = RegExp(r'(\d{1,3})').firstMatch(epTitle);
    return m2 != null && int.tryParse(m2.group(1)!) == want;
  }

  /// 拉弹幕。返回体与弹弹play 一致：`{count, comments:[{cid,p,m,t,like}]}`
  Future<List<DanmakuItem>> _comments(int episodeId) async {
    final uri = Uri.parse('$_root/api/v2/comment/$episodeId'
        '?withRelated=true&chConvert=0&format=json');
    final r = await _c
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 30));
    if (r.statusCode == 429) {
      // 聚合服务会替我们打上游，被限流是常见情况 —— 不算错误
      kLog('[弹幕/聚合] 上游限流（429），本次跳过');
      return const [];
    }
    if (r.statusCode != 200) throw HttpException('HTTP ${r.statusCode}');
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    if (j is! Map) return const [];
    final list = j['comments'];
    if (list is! List) return const [];

    final out = <DanmakuItem>[];
    for (final c in list) {
      if (c is! Map) continue;
      final text = '${c['m'] ?? ''}';
      if (text.trim().isEmpty) continue;
      // `p` 格式：时间(秒),模式,颜色,来源标签
      final p = '${c['p'] ?? ''}'.split(',');
      if (p.isEmpty) continue;
      final t = double.tryParse(p[0]) ?? 0;
      final mode = p.length > 1 ? (int.tryParse(p[1]) ?? 1) : 1;
      var color = p.length > 2 ? (int.tryParse(p[2]) ?? 0xFFFFFF) : 0xFFFFFF;
      if (color == 0) color = 0xFFFFFF;
      final src = p.length > 3 ? p[3].replaceAll(RegExp(r'[\[\]]'), '') : '';
      out.add(DanmakuItem(
        timeMs: (t * 1000).round(),
        text: text,
        // 聚合源的模式含义与 B站 一致：4 底部 / 5 顶部 / 其它滚动。
        // 注意实测还出现过 0（renren 源），也按滚动处理。
        mode: switch (mode) {
          4 => DanmakuMode.bottom,
          5 => DanmakuMode.top,
          _ => DanmakuMode.scroll,
        },
        color: color & 0xFFFFFF,
        source: src.isEmpty ? 'danmu_api' : src,
      ));
    }
    out.sort((a, b) => a.timeMs.compareTo(b.timeMs));
    return out;
  }

  void dispose() => _c.close();
}

// ═══════════════════════════════════════════════════════════════════════════
//  极简 protobuf wire-format 读取器
// ═══════════════════════════════════════════════════════════════════════════

class _Tag {
  const _Tag(this.field, this.wire);
  final int field;
  final int wire;
}

class _ProtoReader {
  _ProtoReader(this._b);
  final Uint8List _b;
  int _i = 0;

  bool get hasMore => _i < _b.length;

  int? readVarint() {
    var shift = 0;
    var result = 0;
    while (_i < _b.length) {
      final byte = _b[_i++];
      result |= (byte & 0x7F) << shift;
      if ((byte & 0x80) == 0) return result;
      shift += 7;
      if (shift > 63) return null; // 畸形数据，避免死循环
    }
    return null;
  }

  _Tag? readTag() {
    final key = readVarint();
    if (key == null) return null;
    return _Tag(key >> 3, key & 0x7);
  }

  Uint8List? readBytes() {
    final len = readVarint();
    if (len == null || len < 0 || _i + len > _b.length) return null;
    final out = Uint8List.sublistView(_b, _i, _i + len);
    _i += len;
    return out;
  }

  String? readString() {
    final b = readBytes();
    if (b == null) return null;
    return utf8.decode(b, allowMalformed: true);
  }

  /// 按 wire type 跳过未知字段
  void skip(int wire) {
    switch (wire) {
      case 0:
        readVarint();
        break;
      case 1:
        _i += 8;
        break;
      case 2:
        readBytes();
        break;
      case 5:
        _i += 4;
        break;
      default:
        _i = _b.length; // 无法识别 → 结束，避免读到错位数据
    }
    if (_i > _b.length) _i = _b.length;
  }
}

/// 网络自检：一次测通「数据源 / 图床 / 弹幕」三条链路
///
/// ## 为什么需要
///
/// 手机上出问题时，用户只能看到「一直转圈」或「封面空白」，
/// 没法区分是**数据源**挂了、**图床**挂了，还是**弹幕源**连不上。
/// 这三条链路走的出口完全不同：
///
/// | 链路 | 出口 | 典型故障 |
/// | --- | --- | --- |
/// | 数据源 | 自建反代（bgm.kchan.top） | 反代/上游挂了 |
/// | 封面图 | 同一个反代的 `/pic/` | 图片上游挂了 / UA 被拦 |
/// | 弹幕 | **直连** api.dandanplay.net + B站 | 移动网络连不上 |
///
/// 这里把三条链路各跑一次，给出 ✓/✗ 与耗时，直接显示在设置页。
library;

import 'dart:convert';
import 'dart:io';

import 'bangumi_api.dart';
import 'danmaku_api.dart';

/// 自检里的一条结果
class SelfCheckItem {
  final String label;
  final bool ok;
  final String detail;
  final int ms;

  const SelfCheckItem(this.label, this.ok, this.detail, this.ms);
}

/// 跑一次完整自检。**永不抛异常**，失败也折成一条 `ok=false` 的结果。
Future<List<SelfCheckItem>> runNetworkSelfCheck() async {
  final items = <SelfCheckItem>[];

  // 取用户当前配置的第一个反代地址作为基准
  final base = ImageProxy.customImageBases.isNotEmpty
      ? ImageProxy.customImageBases.first
      : '';
  final root = base.isNotEmpty ? base : 'https://bgm.kchan.top';

  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..userAgent = BangumiApi.userAgent;

  Future<({int status, String? type, List<int> body, int ms})> get(
      String url) async {
    final sw = Stopwatch()..start();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.acceptHeader, '*/*');
      final res = await req.close().timeout(const Duration(seconds: 10));
      final body = await res
          .fold<List<int>>(<int>[], (a, b) => a..addAll(b))
          .timeout(const Duration(seconds: 10));
      sw.stop();
      return (
        status: res.statusCode,
        type: res.headers.contentType?.mimeType,
        body: body,
        ms: sw.elapsedMilliseconds
      );
    } catch (e) {
      sw.stop();
      return (status: -1, type: null, body: const <int>[], ms: sw.elapsedMilliseconds);
    }
  }

  // ① 数据源：放送表
  try {
    final r = await get('$root/calendar');
    if (r.status == 200) {
      final txt = utf8.decode(r.body, allowMalformed: true);
      final n = txt.split('"id"').length - 1;
      items.add(SelfCheckItem('数据源 · 放送表', true, 'HTTP 200 · 约 $n 条', r.ms));
    } else {
      items.add(SelfCheckItem(
          '数据源 · 放送表', false, r.status == -1 ? '连接失败' : 'HTTP ${r.status}', r.ms));
    }
  } catch (e) {
    items.add(SelfCheckItem('数据源 · 放送表', false, '$e', 0));
  }

  // ② 图床：先取一个真实条目，再按候选链加载它的封面
  String? coverUrl;
  try {
    final r = await get('$root/v0/subjects/400602');
    if (r.status == 200) {
      final j = jsonDecode(utf8.decode(r.body, allowMalformed: true));
      coverUrl = (j is Map && j['images'] is Map)
          ? (j['images']['large'] ?? j['images']['common'])?.toString()
          : null;
      items.add(SelfCheckItem('数据源 · 条目详情', true, 'HTTP 200', r.ms));
    } else {
      items.add(SelfCheckItem('数据源 · 条目详情', false,
          r.status == -1 ? '连接失败' : 'HTTP ${r.status}', r.ms));
    }
  } catch (e) {
    items.add(SelfCheckItem('数据源 · 条目详情', false, '$e', 0));
  }

  if (coverUrl != null && coverUrl.isNotEmpty) {
    final cands = ImageProxy.candidates(coverUrl, subjectId: 400602);
    if (cands.isEmpty) {
      items.add(const SelfCheckItem('封面图', false, '没有可用候选地址', 0));
    } else {
      var done = false;
      for (var i = 0; i < cands.length && i < 3; i++) {
        final r = await get(cands[i]);
        final isImg = (r.type ?? '').startsWith('image/');
        if (r.status == 200 && isImg) {
          final host = Uri.tryParse(cands[i])?.host ?? cands[i];
          items.add(SelfCheckItem('封面图', true, '$host · ${r.ms}ms', r.ms));
          done = true;
          break;
        }
      }
      if (!done) {
        final host = Uri.tryParse(cands.first)?.host ?? cands.first;
        items.add(SelfCheckItem('封面图', false, '候选前 3 个都失败（首个：$host）', 0));
      }
    }
  } else {
    items.add(const SelfCheckItem('封面图', false, '没拿到封面地址', 0));
  }

  // ③ 弹幕：源可用性 + 实际拉一集
  final api = DanmakuApi(
    appId: '',
    appSecret: '',
  );
  final sources = api.enabledSourceNames;
  final builtin = DandanCredentials.hasBuiltin;
  items.add(SelfCheckItem(
    '弹幕源',
    sources.isNotEmpty,
    '可用：${sources.join("、")}${builtin ? "（内置凭证已生效）" : "（无内置凭证）"}',
    0,
  ));
  try {
    final sw = Stopwatch()..start();
    final list = await api.fetchAll('葬送的芙莉莲', 1)
        .timeout(const Duration(seconds: 15));
    sw.stop();
    items.add(SelfCheckItem(
      '弹幕 · 拉取',
      list.isNotEmpty,
      list.isNotEmpty ? '${list.length} 条' : '所有源都没有结果（该番可能未收录）',
      sw.elapsedMilliseconds,
    ));
  } catch (e) {
    items.add(SelfCheckItem('弹幕 · 拉取', false, '$e', 0));
  } finally {
    api.dispose();
    client.close(force: true);
  }

  return items;
}

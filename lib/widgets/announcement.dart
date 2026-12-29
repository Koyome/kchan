import 'dart:convert';

import 'package:flutter/material.dart';

import 'package:crypto/crypto.dart';
import '../store/local_store.dart';
import '../api/update_service.dart';
import '../theme.dart' show kAppVersionNumber;
import 'update_prompt.dart' show canPresentNotices;
import 'k_notice_dialog.dart';
import 'remote_announcement.dart';

/// 开屏公告（首次打开显示，关闭后 14 天内不再出现）
///
/// ## 【v2.2.0】从「写死在代码里」改成「数据驱动」
///
/// 旧实现是 `const kAnnouncementTitle/kAnnouncementBody` 两个常量，
/// 改一个字都要重新出包 —— 用户明确要求「可自行编辑 + 一键推送」。
///
/// 现在的内容来源有三级（优先级从高到低）：
///   1. **本地自定义**（设置 → 公告 → 编辑开屏公告；存在 settings 里）；
///   2. **远程 splash**（`announcement.json` 里的 `splash` 对象，
///      桌面 `Publish-Announcement.cmd` 一键推送，与远程公告同一份 JSON）；
///   3. **内置默认文案**（本文件里的 [SplashAnnouncement.builtin]）。
///
/// 展示节流两条规则，取「或」：
///   · 距上次关闭 ≥ 14 天；
///   · 公告 `id` 变了（推送新公告 → 所有用户立刻看到，不用等 14 天）。
///
/// 这样「推送即生效」与「不骚扰用户」两件事同时成立。
class SplashAnnouncement {
  /// 唯一标识。内置文案固定用一个常量 id；远程/自定义用推送时的时间戳。
  final String id;
  final String title;
  final String body;
  final String image;

  /// 关闭后多少天内不再提示（默认 14，远程可覆盖）
  final int days;

  const SplashAnnouncement({
    required this.id,
    required this.title,
    required this.body,
    this.image = '',
    this.days = 14,
  });

  bool get hasContent =>
      title.trim().isNotEmpty && (body.trim().isNotEmpty || image.isNotEmpty);

  /// 内置默认公告（就是原来代码里那份，内容一字未改）
  static const SplashAnnouncement builtin = SplashAnnouncement(
    id: 'builtin-2.2.0',
    title: '关于 K酱，想和你说几句',
    body: '''
你好，占用你一点时间，看完这份公告。

我是 K酱 的开发者。这是我第一次做中小型软件项目，经验和技术力都还有不足——
开发过程中有 AI 协助，用到的是：GPT-6sol、Kimi-K3、DeepSeek V4.1 flash-1017。
第一次做软件，难免有小 bug 和体验不好的地方，还请多包涵。

K酱 是完全免费、无广告、开源的软件，不会向你收取或索要任何费用。
如果你是花钱从别人手上买到它的，请立刻联系对方退款。
如果你是从正规渠道拿到 K酱，也请不要在网上大肆传播——
它仅用于个人学习和测试，不会收集或记录任何人的信息。

免责声明
本软件不提供、不存储、不制作任何音视频内容；所有播放地址均来自第三方公开页面，
版权归原权利人所有。仅供个人学习交流，请于 24 小时内删除，喜欢请支持正版。
因使用本软件产生的任何后果由使用者自行承担。''',
  );

  SplashAnnouncement copyWith({
    String? id,
    String? title,
    String? body,
    String? image,
    int? days,
  }) => SplashAnnouncement(
    id: id ?? this.id,
    title: title ?? this.title,
    body: body ?? this.body,
    image: image ?? this.image,
    days: days ?? this.days,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'body': body,
    if (image.isNotEmpty) 'image': image,
    'days': days,
  };

  static SplashAnnouncement? tryParse(String raw) {
    if (raw.trim().isEmpty) return null;
    try {
      final j = jsonDecode(raw);
      if (j is! Map) return null;
      return fromJson(j.cast<String, dynamic>());
    } catch (_) {
      return null;
    }
  }

  static SplashAnnouncement? fromJson(Map<String, dynamic> j) {
    final title = (j['title'] ?? '').toString().trim();
    final body = (j['body'] ?? '').toString().trim();
    if (title.isEmpty) return null;
    final rawImage = (j['image'] ?? '').toString().trim();
    final image =
        rawImage.startsWith('http://') || rawImage.startsWith('https://')
        ? rawImage
        : '';
    if (body.isEmpty && image.isEmpty) return null;
    return SplashAnnouncement(
      id: (j['id'] ?? '').toString().trim().isEmpty
          ? sha256
                .convert(utf8.encode(jsonEncode([title, body, image])))
                .toString()
          : j['id'].toString().trim(),
      title: title,
      body: body,
      image: image,
      days: int.tryParse('${j['days'] ?? 14}') ?? 14,
    );
  }
}

/// 解析当前生效的开屏公告（本地自定义 → 远程 splash → 内置）
SplashAnnouncement resolveSplash(Map<String, dynamic>? data) {
  final local = SplashAnnouncement.tryParse(Store.settings.splashOverrideJson);
  if (local != null) return local;
  final splash = data?['splash'];
  if (splash is Map<String, dynamic>) {
    return SplashAnnouncement.fromJson(splash) ?? SplashAnnouncement.builtin;
  }
  return SplashAnnouncement.builtin;
}

/// 是否需要展示（14 天节流 **或** 公告 id 变了）
bool shouldShowAnnouncement([SplashAnnouncement? splash]) {
  final s = splash ?? SplashAnnouncement.builtin;
  final seen = Store.settings.splashSeenId;
  if (s.id.isNotEmpty && s.id != seen) return true;
  final last = Store.settings.announcementClosedAtMs;
  if (last <= 0) return true;
  final days = DateTime.now()
      .difference(DateTime.fromMillisecondsSinceEpoch(last))
      .inDays;
  return days >= s.days;
}

/// A fresh installation records a baseline. Older clients may already have
/// acknowledged an announcement or accepted this release.
bool isInstalledUpgrade(
  String current,
  String previous, {
  bool legacyInstall = false,
}) => previous.isEmpty
    ? legacyInstall
    : UpdateService.compare(current, previous) > 0;

Future<bool> maybeShowAnnouncement(
  BuildContext context, {
  bool showSplash = true,
}) async {
  final settings = Store.settings;
  const installed = kAppVersionNumber;
  final previous = settings.lastInstalledVersion;
  final upgraded = isInstalledUpgrade(
    installed,
    previous,
    legacyInstall:
        settings.announcementClosedAtMs > 0 ||
        (settings.updatePromptVersion.isNotEmpty &&
            UpdateService.compare(settings.updatePromptVersion, installed) ==
                0),
  );
  if (!upgraded && previous.isEmpty) {
    await settings.rememberInstalledVersion(installed);
  }
  final data = await fetchAnnouncementJson();
  if (!context.mounted || !canPresentNotices(context)) return false;
  final title = data?['title']?.toString() ?? '';
  final version = RegExp(
    r'^(?:K酱|Kchan)?\s*v?(\d+\.\d+\.\d+)\s*(?:版本)?(?:更新|发布)',
    caseSensitive: false,
  ).firstMatch(title.trim())?[1];
  final release = version != null;
  final sameRelease = release && UpdateService.compare(version, installed) == 0;
  if (upgraded) {
    final note = sameRelease && data != null
        ? (data['body']?.toString().trim() ?? '')
        : '';
    await showKNotice(
      context,
      category: '更新完成',
      title: '已更新至 v$installed',
      body: AnnouncementContent(
        imageUrl: '',
        body: note.isNotEmpty ? note : '已安装新版本。你可以在「我的 → 更新公告」查看历次更新。',
      ),
      accept: '我知道了',
      onShown: () {
        settings.rememberReleaseNotes(installed);
        settings.rememberInstalledVersion(installed);
        if (sameRelease && data != null) markRemoteSeen(data);
      },
    );
    if (settings.lastInstalledVersion != installed) return false;
  } else if (showSplash) {
    final splash = resolveSplash(data);
    if ((data != null ||
            settings.splashSeenId.isEmpty ||
            settings.splashSeenId == splash.id) &&
        shouldShowAnnouncement(splash)) {
      await showSplashDialog(context, splash);
    }
  }
  if (data == null || !context.mounted || !canPresentNotices(context)) {
    return false;
  }
  // Older notes belong in history. New releases have a platform-specific prompt.
  if (!release || (sameRelease && settings.seenReleaseNotes != installed)) {
    return maybeShowRemoteAnnouncement(
      context,
      data,
      onReleaseShown: release
          ? () => settings.rememberReleaseNotes(installed)
          : null,
    );
  }
  return true;
}

Future<void> showSplashDialog(
  BuildContext context,
  SplashAnnouncement splash,
) async {
  final accepted = await showKNotice(
    context,
    category: '开屏公告',
    title: splash.title,
    body: AnnouncementContent(imageUrl: splash.image, body: splash.body),
    footnote: splash.days > 0 ? '确认后，${splash.days} 天内不再提示这条公告' : null,
    accept: '我知道了',
  );
  if (!accepted) return;
  await Store.settings.setAnnouncementClosedAtMs(
    DateTime.now().millisecondsSinceEpoch,
  );
  await Store.settings.setSplashSeenId(splash.id);
}

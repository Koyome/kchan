import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'system_proxy.dart' show createProxyAwareDnsClient;

import '../models.dart';
import 'bangumi_api.dart' show BangumiApi;
import 'bangumi_comments.dart';
import 'bangumi_routes.dart';
import 'episode_union.dart' show matchEpisodes;

/// Keep source-local episode numbers separate from the IDs used by Bangumi.
int discussionEpisodeId({
  required List<Episode> episodes,
  required int knownId,
  required double current,
  required Iterable<int> eligible,
  required bool hasSourceList,
}) {
  if (knownId > 0 &&
      (episodes.isEmpty || episodes.any((ep) => ep.id == knownId))) {
    return knownId;
  }
  if (!current.isFinite || current <= 0) return 0;
  if (current == current.truncateToDouble()) {
    final numbers = hasSourceList ? eligible : [current.toInt()];
    return matchEpisodes(episodes, numbers)[current.toInt()]?.id ?? 0;
  }
  final matches = episodes.where((e) => e.type == 0 && e.sort == current);
  return matches.length == 1 ? matches.first.id : 0;
}

class EpisodeThread {
  const EpisodeThread(this.id, this.post, this.replies);
  final int id;
  final BangumiComment? post;
  final List<BangumiComment> replies;
  int get count => (post == null ? 0 : 1) + replies.length;
  int get createdAt => post?.updatedAt ?? replies.first.updatedAt;

  static BangumiComment? _read(Map row) {
    if ((row['state'] ?? 0) != 0) return null;
    final time = row['createdAt'];
    return BangumiComment.fromJson({
      'user': row['user'],
      'comment': row['content'],
      'updatedAt': time is num && time > 0 && time < 100000000000
          ? time.toInt()
          : 0,
    });
  }

  static List<EpisodeThread> parse(dynamic raw, {int? episodeId}) {
    final rows = raw is Map ? raw['data'] : raw;
    if (rows is! List) throw const FormatException();
    final threads = <EpisodeThread>[];
    for (final row in rows.whereType<Map>()) {
      if (episodeId != null &&
          row['mainID'] != null &&
          row['mainID'] != episodeId) {
        throw const FormatException('Unexpected episode');
      }
      final post = _read(row);
      final nested = row['replies'];
      final replies = nested is List
          ? nested
                .whereType<Map>()
                .map(_read)
                .whereType<BangumiComment>()
                .toList()
          : <BangumiComment>[];
      if (post == null && replies.isEmpty) continue;
      replies.sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
      threads.add(
        EpisodeThread((row['id'] as num?)?.toInt() ?? 0, post, replies),
      );
    }
    return threads;
  }
}

/// Public, read-only requests. No collection credentials enter these endpoints.
class EpisodeDiscussions {
  EpisodeDiscussions({http.Client Function()? createClient})
    : _create = createClient;
  final http.Client Function()? _create;
  static final instance = EpisodeDiscussions();
  final _loading = <int, Future<List<EpisodeThread>>>{};
  final _recent = <int, ({DateTime at, List<EpisodeThread> threads})>{};
  Future<List<EpisodeThread>> load(int id, {bool force = false}) {
    if (id <= 0) throw const CommentsException('没有找到对应的 Bangumi 分集。');
    final hit = _recent[id];
    if (!force &&
        hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 1)) {
      return Future.value(hit.threads);
    }
    return _loading.putIfAbsent(
      id,
      () => _fetch(id).whenComplete(() {
        _loading.remove(id);
      }),
    );
  }

  Future<List<EpisodeThread>> _fetch(int id) async {
    final live = <http.Client>{};
    try {
      final threads = await firstBangumiRead(
        const ['bgm.kchan.top', 'api.kchan.top', 'next.bgm.tv'],
        (host) async {
          final client =
              _create?.call() ??
              (host == 'api.kchan.top'
                  ? IOClient(createProxyAwareDnsClient())
                  : http.Client());
          live.add(client);
          try {
            final request =
                http.Request(
                    'GET',
                    Uri.https(host, '/p1/episodes/$id/comments'),
                  )
                  ..followRedirects = false
                  ..headers.addAll({
                    'User-Agent': BangumiApi.userAgent,
                    'Accept': 'application/json',
                  });
            final response = await client
                .send(request)
                .timeout(const Duration(seconds: 16));
            if (response.statusCode != 200) throw const FormatException();
            // A busy episode can take over 20 s to download on a slow link.
            // Give the body its own bounded download window after headers.
            final bytes = await response.stream.toBytes().timeout(
              const Duration(seconds: 40),
            );
            return EpisodeThread.parse(
              jsonDecode(utf8.decode(bytes)),
              episodeId: id,
            );
          } finally {
            if (live.remove(client)) client.close();
          }
        },
      );
      _recent.remove(id);
      _recent[id] = (at: DateTime.now(), threads: threads);
      if (_recent.length > 4) _recent.remove(_recent.keys.first);
      return threads;
    } catch (_) {
      throw const CommentsException('分集评论暂时无法加载，请重试。');
    } finally {
      for (final client in live) {
        client.close();
      }
      live.clear();
    }
  }
}

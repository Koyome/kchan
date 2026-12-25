import 'danmaku_source.dart';

/// A single video's community posts. Pages can arrive after a send acknowledgement.
class DanmakuFeed {
  final _posts = <int, DanmakuItem>{};
  bool get hasPosts => _posts.isNotEmpty;
  List<DanmakuItem> external = const [];

  DanmakuItem? add(Map row) {
    final id = row['id'];
    final time = row['timeMs'];
    final body = row['text'];
    if (id is! int ||
        id <= 0 ||
        time is! int ||
        time < 0 ||
        body is! String ||
        body.isEmpty ||
        body.runes.length > 50) {
      return null;
    }
    return _posts.putIfAbsent(
      id,
      () => DanmakuItem(
        timeMs: time,
        text: body,
        selfSend: row['mine'] == true,
        mode: DanmakuMode.scroll,
        color: 0xFFFFFF,
        source: 'kchan',
      ),
    );
  }

  List<DanmakuItem> timeline() =>
      [...external, ..._posts.values]
        ..sort((a, b) => a.timeMs.compareTo(b.timeMs));
}

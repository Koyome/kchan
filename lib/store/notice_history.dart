import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class NoticeEntry {
  const NoticeEntry(
    this.id,
    this.title,
    this.body,
    this.image,
    this.date, {
    this.release = false,
  });
  final String id, title, body, image;
  final DateTime? date;
  final bool release;

  static DateTime? published(Map data) {
    final raw = (data['time'] ?? data['publishedAt'] ?? '').toString().trim();
    final stamp = RegExp(r'^(\d{4})[-/.](\d\d?)[-/.](\d\d?)').firstMatch(raw);
    if (stamp != null) {
      final y = int.parse(stamp[1]!),
          m = int.parse(stamp[2]!),
          d = int.parse(stamp[3]!);
      final day = DateTime.utc(y, m, d);
      if (day.month == m && day.day == d && day.year == y) {
        final time = DateTime.tryParse(raw);
        if (time == null) return day;
        return time.isUtc
            ? time.add(const Duration(hours: 8))
            : DateTime.utc(y, m, d, time.hour, time.minute, time.second);
      }
    }
    final id = data['id'].toString();
    if (RegExp(r'^\d{10}(\d{3})?$').hasMatch(id)) {
      final ms = int.parse(id) * (id.length == 10 ? 1000 : 1);
      return DateTime.fromMillisecondsSinceEpoch(
        ms,
        isUtc: true,
      ).add(const Duration(hours: 8));
    }
    return null;
  }

  String get dateText {
    final day = date;
    if (day == null) return '发布日期未知';
    return day.toIso8601String().substring(0, 10);
  }

  static NoticeEntry? parse(Map data) {
    final title = (data['title'] ?? '').toString().trim();
    final id = (data['id'] ?? '').toString().trim();
    if (id.isEmpty || title.isEmpty) return null;
    final image = (data['image'] ?? '').toString().trim();
    return NoticeEntry(
      id,
      title,
      (data['body'] ?? '').toString().trim(),
      image.startsWith('https://') ? image : '',
      published(data),
      release: data['release'] == true,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'body': body,
    'image': image,
    if (date != null) 'time': date!.toIso8601String().replaceFirst('Z', ''),
    if (release) 'release': true,
  };
}

class NoticeHistory {
  static const _key = 'announcement_history_v1';
  static Future<void>? _writing;
  static List<NoticeEntry>? _seed;

  static List<NoticeEntry> merge(Iterable<NoticeEntry> existing, Map data) {
    final byId = {for (final item in existing) item.id: item};
    final history = data['history'];
    for (final entry in [
      if (history is List) ...history.whereType<Map>(),
      data,
    ]) {
      final notice = NoticeEntry.parse(entry);
      if (notice != null) byId[notice.id] = notice;
    }
    return byId.values.toList()..sort(
      (a, b) => (b.date?.millisecondsSinceEpoch ?? 0).compareTo(
        a.date?.millisecondsSinceEpoch ?? 0,
      ),
    );
  }

  static Future<List<NoticeEntry>> _cached() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final list = jsonDecode(sp.getString(_key) ?? '[]') as List;
      return list
          .whereType<Map>()
          .map(NoticeEntry.parse)
          .whereType<NoticeEntry>()
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> remember(Map data) {
    final write = (_writing ?? Future<void>.value())
        .then((_) async {
          final items = merge(await _cached(), data).take(150).toList();
          final sp = await SharedPreferences.getInstance();
          final value = jsonEncode(items);
          if (sp.getString(_key) != value) await sp.setString(_key, value);
        })
        .catchError((Object _) {});
    _writing = write;
    return write.whenComplete(() {
      if (identical(_writing, write)) _writing = null;
    });
  }

  static Future<List<NoticeEntry>> load() async {
    if (_seed == null) {
      try {
        final source =
            jsonDecode(
                  await rootBundle.loadString('assets/notice_history.json'),
                )
                as List;
        _seed = source
            .whereType<Map>()
            .map(NoticeEntry.parse)
            .whereType<NoticeEntry>()
            .toList();
      } catch (_) {
        /* Still show local announcements without the bundled archive. */
      }
    }
    await _writing;
    return merge(_seed ?? const [], {
      'history': (await _cached()).map((e) => e.toJson()).toList(),
    });
  }
}

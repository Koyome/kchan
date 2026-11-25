import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ad_trace_playlist.dart';

class EpisodeAdReport {
  EpisodeAdReport(this.subject, this.episode, this.line);

  final String subject;
  final String episode;
  final String line;
  final startedAt = DateTime.now();
  String _route = '等待播放器读取本集';
  bool _pending = true;
  final _manifests = <String, String>{};
  final _marks = <String>[];
  VoidCallback? _changed;

  void useRoute(String route, {bool discardProxy = false}) {
    if (discardProxy) _manifests.clear();
    _route = route;
    _pending = false;
    _changed?.call();
  }

  bool useRouteIfPending(String route) {
    if (!_pending) return false;
    useRoute(route, discardProxy: true);
    return true;
  }

  void record(
    AdTracePlaylist trace,
    String source,
    String decision, {
    bool sample = false,
  }) {
    if (trace.master) return;
    final findings = trace.findings.toList();
    final prefix = sample ? '旁路抽查' : '播放使用的清单';
    final result = findings.isEmpty
        ? (trace.segmentCount == 0 ? '没有读取到可分析分片' : '未发现可识别的插入广告')
        : '发现 ${findings.length} 处广告或疑似信号';
    final lines = [
      '$prefix · $source · ${trace.segmentCount} 片\n$result · $decision',
      for (final f in findings.take(24))
        '${_time(f.startMs)}–${_time(f.endMs)}  ${f.source}\n'
            '${f.evidence} · ${sample ? '抽查，无法确认实际播放结果' : _verdict(f)}',
      if (findings.length > 24) '另有 ${findings.length - 24} 处信号',
    ];
    final text = lines.join('\n\n');
    final key = '$prefix/$source/${trace.manifest}';
    if (_manifests[key] == text) return;
    _manifests.remove(key);
    _manifests[key] = text;
    if (_manifests.length > 6) _manifests.remove(_manifests.keys.first);
    _changed?.call();
  }

  void mark(int positionMs) {
    final mark = '${_time(positionMs)}  手动标记 · 实际播放中看到疑似广告';
    if (_marks.contains(mark)) return;
    _marks.add(mark);
    if (_marks.length > 12) _marks.removeAt(0);
    _changed?.call();
  }

  String get text => [
    [subject, episode, line].where((part) => part.isNotEmpty).join(' · '),
    startedAt.toLocal().toString().substring(0, 19),
    _route,
    ..._manifests.values.toList().reversed,
    ..._marks,
  ].join('\n\n');

  static String _verdict(AdTraceFinding finding) {
    if (finding.removed == 0) return '未剔除（保留在清单）';
    if (finding.retained == 0) return '已剔除 ${finding.removed} 片';
    return '部分剔除 ${finding.removed} 片，保留 ${finding.retained} 片';
  }

  static String _time(int ms) {
    final sec = ms ~/ 1000;
    return '${sec ~/ 60}:${(sec % 60).toString().padLeft(2, '0')}.'
        '${(ms % 1000 ~/ 100).toString()}';
  }
}

/// Device-only journal. Store the rendered report instead of playback URLs.
class AdPlaybackLog extends ChangeNotifier {
  AdPlaybackLog._();

  static final instance = AdPlaybackLog._();
  static const _key = 'ios_episode_ad_reports_v1';
  final _entries = <String, String>{};
  Future<SharedPreferences>? _preferences;
  Timer? _pendingSave;

  Iterable<String> get reports => _entries.values.toList().reversed;

  Future<SharedPreferences> _load() => _preferences ??= _read();

  Future<SharedPreferences> _read() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_key);
    if (stored != null) {
      try {
        final previous = Map<String, String>.from(jsonDecode(stored) as Map);
        final merged = {...previous, ..._entries};
        _entries
          ..clear()
          ..addAll(merged);
        _trim();
        notifyListeners();
      } catch (_) {}
    }
    return prefs;
  }

  void open() => unawaited(_load().then<void>((_) {}, onError: (Object _) {}));

  void track(EpisodeAdReport report) {
    open();
    final id = report.startedAt.microsecondsSinceEpoch.toString();
    void update() {
      if (_entries[id] == report.text) return;
      _entries[id] = report.text;
      _trim();
      notifyListeners();
      _pendingSave ??= Timer(const Duration(milliseconds: 300), () {
        _pendingSave = null;
        unawaited(flush());
      });
    }

    report._changed = update;
    update();
  }

  void _trim() {
    while (_entries.length > 50) {
      _entries.remove(_entries.keys.first);
    }
  }

  Future<void> flush() async {
    if (_entries.isEmpty) return;
    try {
      final prefs = await _load();
      await prefs.setString(_key, jsonEncode(_entries));
    } catch (_) {}
  }
}

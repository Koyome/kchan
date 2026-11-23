import 'dart:convert';

import 'playback_probe.dart';

typedef _TraceSegment = ({
  String origin,
  int sourceMs,
  int? playbackMs,
  int durationMs,
  String signals,
});

/// A diagnostic view of the upstream playlist and the timeline actually served.
/// It has no input into the ad filter.
class AdTracePlaylist {
  AdTracePlaylist(String text, Uri base, Set<int> droppedLines)
    : manifest = PlaybackProbe.hash(text),
      vod = text.contains('#EXT-X-ENDLIST'),
      master = text.contains('#EXT-X-STREAM-INF') {
    final layout = StringBuffer();
    final signals = <String>[];
    var durationMs = 0;
    var sourceMs = 0;
    var playbackMs = 0;
    var cueOpen = false;
    int? cueEndMs;
    var previousHost = '';
    var lineIndex = -1;
    for (final raw in const LineSplitter().convert(text)) {
      lineIndex++;
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#')) {
        final colon = line.indexOf(':');
        final tag = colon == -1 ? line : line.substring(0, colon);
        final value = colon == -1 ? '' : line.substring(colon + 1);
        switch (tag) {
          case '#EXTINF':
            final seconds = double.tryParse(value.split(',').first);
            durationMs = seconds != null && seconds.isFinite && seconds > 0
                ? (seconds * 1000).round()
                : 0;
          case '#EXT-X-MEDIA-SEQUENCE':
            sequence = int.tryParse(value) ?? 0;
          case '#EXT-X-DISCONTINUITY':
            signals.add('disc');
          case '#EXT-X-CUE-OUT':
            cueOpen = true;
            final seconds =
                double.tryParse(value) ??
                double.tryParse(_cueDuration.firstMatch(value)?.group(1) ?? '');
            cueEndMs = seconds != null && seconds.isFinite && seconds > 0
                ? sourceMs + (seconds * 1000).round()
                : null;
            signals.add('cueOut');
          case '#EXT-X-CUE-OUT-CONT':
            cueOpen = true;
            signals.add('cueCont');
          case '#EXT-X-CUE-IN':
            cueOpen = false;
            cueEndMs = null;
            signals.add('cueIn');
          case '#EXT-X-DATERANGE':
            signals.add('dateRange');
            if (value.contains('SCTE35-')) signals.add('scte35');
            if (value.contains('com.apple.hls.interstitial')) {
              signals.add('interstitial');
              final rawAsset = _assetUri.firstMatch(value)?.group(1);
              final assetUri = rawAsset == null ? null : Uri.tryParse(rawAsset);
              if (assetUri != null) {
                final asset = PlaybackProbe.origin(
                  base.resolveUri(assetUri).toString(),
                );
                signals.add('asset=$asset');
              }
            }
          case '#EXT-OATCLS-SCTE35' ||
              '#EXT-X-SCTE35' ||
              '#EXT-X-SPLICEPOINT-SCTE35':
            signals.add('scte35');
        }
        if (line.toLowerCase().contains('ppvod-ad-inject')) {
          signals.add('providerAdTag');
        }
        continue;
      }

      final relative = Uri.tryParse(line);
      final uri = relative == null ? null : base.resolveUri(relative);
      final origin = PlaybackProbe.origin(uri?.toString() ?? '');
      if (master) {
        layout.writeln(origin);
        continue;
      }
      if (durationMs <= 0) continue;
      final host = uri?.host ?? '';
      if (previousHost.isNotEmpty && previousHost != host) {
        signals.add('hostChange');
      }
      previousHost = host;
      if (_adPath.hasMatch(uri?.path ?? '')) signals.add('adPath');
      for (final signal in signals.toSet()) {
        final type = signal.startsWith('asset=') ? 'assetUri' : signal;
        _signalCounts.update(type, (count) => count + 1, ifAbsent: () => 1);
        if (_signalPositions.length < 18) {
          _signalPositions.add('$signal@$sourceMs');
        }
      }
      final signalText = [...signals.toSet(), if (cueOpen) 'inCue'].join(',');
      final removed = droppedLines.contains(lineIndex);
      _segments.add((
        origin: origin,
        sourceMs: sourceMs,
        playbackMs: removed ? null : playbackMs,
        durationMs: durationMs,
        signals: signalText,
      ));
      layout.writeln('$durationMs/$origin/$signalText');
      sourceMs += durationMs;
      if (cueEndMs != null && sourceMs >= cueEndMs) {
        cueOpen = false;
        cueEndMs = null;
      }
      if (!removed) playbackMs += durationMs;
      durationMs = 0;
      signals.clear();
    }
    layoutId = PlaybackProbe.hash(layout.toString());
    sourceDurationMs = sourceMs;
    playbackDurationMs = playbackMs;
  }

  static final _adPath = RegExp(
    r'(^|[/_.-])(ad|ads|adv|advert\w*|sponsor\w*|gg)([/_.-]|$)',
    caseSensitive: false,
  );
  static final _cueDuration = RegExp(r'(?:^|,)DURATION=([^,]+)');
  static final _assetUri = RegExp(r'(?:^|,)X-ASSET-(?:URI|LIST)="([^"]+)"');
  final String manifest;
  final bool vod;
  final bool master;
  final _segments = <_TraceSegment>[];
  final _signalCounts = <String, int>{};
  final _signalPositions = <String>[];
  late final String layoutId;
  late final int sourceDurationMs;
  late final int playbackDurationMs;
  int sequence = 0;

  String get summary =>
      'manifest=$manifest layout=$layoutId kind=${master
          ? 'master'
          : vod
          ? 'vod'
          : 'sliding'} '
      'sequence=$sequence segments=${_segments.length} sourceMs=$sourceDurationMs '
      'servedMs=$playbackDurationMs signals=$_signalCounts tagSourceMs=$_signalPositions';

  /// Position is in the player's time axis. A live window can shift under it.
  String near(int positionMs) {
    if (master) return 'mapping=masterPlaylist';
    if (!vod) return 'mapping=slidingWindow';
    final index = _segments.indexWhere((segment) {
      final start = segment.playbackMs;
      return start != null &&
          positionMs >= start &&
          positionMs < start + segment.durationMs;
    });
    if (index == -1) return 'mapping=outsideServedTimeline';
    final parts = <String>[];
    for (var i = index - 2; i <= index + 2; i++) {
      if (i < 0 || i >= _segments.length) continue;
      final segment = _segments[i];
      parts.add(
        '${i == index ? '*' : ''}${sequence + i}'
        '/src=${segment.sourceMs}/play=${segment.playbackMs ?? 'removed'}'
        '/dur=${segment.durationMs}/${segment.origin}'
        '${segment.signals.isEmpty ? '' : '/${segment.signals}'}',
      );
    }
    return 'mapping=vodApprox near=[${parts.join(' ')}]';
  }
}

import 'dart:async';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';

import '../models.dart';
import 'bangumi_api.dart';
import 'diag_log.dart';
import 'playback_artwork.dart';

typedef IosPlaybackSnapshot = ({
  String episode,
  int positionMs,
  int durationMs,
  double speed,
  bool playing,
  bool buffering,
  bool canNext,
  bool canPrevious,
});

/// One owner per player page. Stale controls must never reach a newer player.
class IosSystemPlayback {
  IosSystemPlayback(this.subject, this.onCommand, {this.poster});

  static const _channel = MethodChannel('me.koyome.kchan/ios_system_playback');
  static int _nextOwner = 0;
  static IosSystemPlayback? _active;

  final Subject subject;
  final ImageProvider? poster;
  final Future<void> Function(String command, int generation, int? positionMs)
  onCommand;
  final int _owner = ++_nextOwner;
  final _clock = Stopwatch()..start();
  int? _generation;
  int? _finishedGeneration;
  int _lastSentAt = 0;
  int _artworkSession = 0;
  bool _artworkRequested = false;
  Uint8List? _artwork;
  IosPlaybackSnapshot? _last;

  Future<void> prepare(int generation) async {
    if (_active == null) _channel.setMethodCallHandler(_receive);
    _active = this;
    _generation = generation;
    _finishedGeneration = null;
    _last = null;
    await _send('prepare', {'generation': generation});
  }

  void sync(IosPlaybackSnapshot state) {
    final finished = _finishedGeneration;
    if (finished != null && state.playing && _active == null) {
      // prepare sends the owner before sync, also when replaying a finished episode.
      unawaited(prepare(finished));
    }
    final generation = _generation;
    if (_active != this || generation == null) return;
    final previous = _last;
    final now = _clock.elapsedMilliseconds;
    final elapsed = now - _lastSentAt;
    if (previous != null) {
      final rate = previous.playing && !previous.buffering ? previous.speed : 0;
      final predicted = previous.positionMs + elapsed * rate;
      if (previous.episode == state.episode &&
          previous.durationMs == state.durationMs &&
          previous.playing == state.playing &&
          previous.buffering == state.buffering &&
          previous.canNext == state.canNext &&
          previous.canPrevious == state.canPrevious &&
          previous.speed == state.speed &&
          (previous.positionMs == state.positionMs ||
              (elapsed < 60000 &&
                  (state.positionMs - predicted).abs() < 1800))) {
        return;
      }
    }
    _last = state;
    _lastSentAt = now;
    unawaited(
      _send('sync', {
        'generation': generation,
        'title': subject.displayName,
        'episode': state.episode,
        'positionMs': state.positionMs,
        'durationMs': state.durationMs,
        'speed': state.speed,
        'playing': state.playing,
        'buffering': state.buffering,
        'canNext': state.canNext,
        'canPrevious': state.canPrevious,
      }),
    );
    if (state.playing && !_artworkRequested) {
      _artworkRequested = true;
      unawaited(_publishArtwork(_artworkSession));
    }
  }

  Future<void> _publishArtwork(int session) async {
    bool current() => _active == this && _artworkSession == session;
    if (_artwork == null) {
      final images = subject.images;
      final urls = {
        images.cover,
        images.medium,
        if (subject.id > 0)
          'https://api.bgm.tv/v0/subjects/${subject.id}/image?type=common',
      };
      final providers = [
        if (poster != null) poster!,
        for (final url in urls.where((url) => url.isNotEmpty))
          for (final candidate in ImageProxy.candidates(
            url,
            subjectId: subject.id,
          ))
            ResizeImage(
              NetworkImage(
                candidate,
                headers: const {'User-Agent': BangumiApi.userAgent},
              ),
              width: 256,
              height: 256,
              policy: ResizeImagePolicy.fit,
            ),
      ];
      for (final provider in providers.toSet()) {
        if (!current()) return;
        try {
          final bytes = await readPlaybackArtwork(provider);
          if (!current()) return;
          if (bytes == null) continue;
          _artwork = bytes;
          break;
        } catch (_) {
          // A failed poster URL can fall back to Bangumi's other image endpoints.
        }
      }
    }
    if (current() && _artwork != null)
      await _send('artwork', {'artwork': _artwork});
  }

  void suspend() {
    _finishedGeneration = null;
    if (_active != this || _generation == null) return;
    _generation = null;
    _last = null;
    unawaited(_send('suspend'));
  }

  void finish() {
    final generation = _generation ?? _finishedGeneration;
    clear();
    _finishedGeneration = generation;
  }

  void clear() {
    _finishedGeneration = null;
    if (_active != this) return;
    _active = null;
    _artworkSession++;
    _artworkRequested = false;
    _generation = null;
    _last = null;
    _channel.setMethodCallHandler(null);
    unawaited(_send('clear'));
  }

  static Future<void> _receive(MethodCall call) async {
    final active = _active;
    final args = call.arguments;
    if (active == null || args is! Map || args['owner'] != active._owner) {
      return;
    }
    final generation = active._generation;
    if (generation == null || generation != args['generation']) return;
    await active.onCommand(call.method, generation, args['positionMs'] as int?);
  }

  Future<void> _send(
    String method, [
    Map<String, Object?> data = const {},
  ]) async {
    try {
      await _channel.invokeMethod<void>(method, {'owner': _owner, ...data});
    } catch (error) {
      kLog('[iOS 系统播放] $method 失败：$error');
    }
  }
}

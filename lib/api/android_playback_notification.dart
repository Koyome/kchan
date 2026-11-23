import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';

import '../models.dart';
import 'bangumi_api.dart';
import 'diag_log.dart';

/// Bridges the current Android player to the system media controls.
class AndroidPlaybackNotification {
  AndroidPlaybackNotification(this.subject, this.onCommand);

  static const _channel = MethodChannel(
    'me.koyome.kchan/playback_notification',
  );
  static int _nextOwner = 0;
  static AndroidPlaybackNotification? _active;

  final Subject subject;
  final Future<void> Function(String, int) onCommand;
  final int _owner = ++_nextOwner;
  int? _generation;
  String? _episode;
  String? _state;
  bool _requestedArtwork = false;
  Uint8List? _artwork;

  void show({
    required int generation,
    required String episode,
    required String source,
    required bool playing,
    required bool buffering,
    required bool canSkip,
  }) {
    if (_active == null) _channel.setMethodCallHandler(_handleCommand);
    _active = this;
    _generation = generation;
    _episode = episode;
    _state = _playbackState(playing, buffering);
    final art = _artwork;
    _send('show', {
      'generation': generation,
      'title': subject.displayName,
      'episode': episode,
      'source': source,
      'state': _state,
      'canSkip': canSkip,
      if (art != null) 'artwork': art,
    });
    if (!_requestedArtwork) {
      _requestedArtwork = true;
      unawaited(_loadArtwork());
    }
  }

  void updateEpisode(String episode) {
    if (_active != this || _generation == null || episode == _episode) return;
    _episode = episode;
    _send('episode', {'episode': episode});
  }

  void syncState({required bool playing, required bool buffering}) {
    if (_active != this || _generation == null) return;
    final state = _playbackState(playing, buffering);
    if (state == _state) return;
    _state = state;
    _send('state', {'state': state});
  }

  void suspend() {
    if (_active != this || _generation == null) return;
    _generation = null;
    _send('suspend');
  }

  void clear() {
    if (_active != this) return;
    _active = null;
    _generation = null;
    _channel.setMethodCallHandler(null);
    _send('clear');
  }

  static String _playbackState(bool playing, bool buffering) =>
      playing ? (buffering ? 'buffering' : 'playing') : 'paused';

  static Future<void> _handleCommand(MethodCall call) async {
    final active = _active;
    final args = call.arguments;
    if (active == null || args is! Map || args['owner'] != active._owner) {
      return;
    }
    final generation = active._generation;
    if (generation == null || args['generation'] != generation) return;
    await active.onCommand(call.method, generation);
  }

  void _send(String method, [Map<String, Object?> extra = const {}]) {
    unawaited(
      _channel
          .invokeMethod<void>(method, {'owner': _owner, ...extra})
          .catchError((Object error) {
            kLog('[播放通知] $method 失败：$error');
          }),
    );
  }

  Future<void> _loadArtwork() async {
    final cover = subject.images.cover;
    final url = cover.isEmpty && subject.id > 0
        ? 'https://api.bgm.tv/v0/subjects/${subject.id}/image?type=common'
        : cover;
    if (url.isEmpty) return;
    for (final candidate in ImageProxy.androidCoverCandidates(
      url,
      subjectId: subject.id,
    )) {
      if (_active != this) return;
      ImageInfo? image;
      try {
        image = await _resolveArtwork(candidate);
        if (image == null) continue;
        final bytes = await image.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        if (bytes == null) continue;
        _artwork = bytes.buffer.asUint8List(
          bytes.offsetInBytes,
          bytes.lengthInBytes,
        );
        if (_active == this) _send('artwork', {'artwork': _artwork});
        return;
      } catch (_) {
        // The system card already has the app icon.
      } finally {
        image?.dispose();
      }
    }
  }

  Future<ImageInfo?> _resolveArtwork(String url) async {
    final stream = ResizeImage(
      NetworkImage(url, headers: const {'User-Agent': BangumiApi.userAgent}),
      width: 256,
      height: 256,
      policy: ResizeImagePolicy.fit,
    ).resolve(ImageConfiguration.empty);
    final loaded = Completer<ImageInfo?>();
    final listener = ImageStreamListener(
      (image, _) {
        if (loaded.isCompleted) {
          image.dispose();
        } else {
          loaded.complete(image);
        }
      },
      onError: (_, _) {
        if (!loaded.isCompleted) loaded.complete(null);
      },
    );
    stream.addListener(listener);
    try {
      return await loaded.future.timeout(
        const Duration(seconds: 4),
        onTimeout: () {
          loaded.complete(null);
          return null;
        },
      );
    } finally {
      stream.removeListener(listener);
    }
  }
}

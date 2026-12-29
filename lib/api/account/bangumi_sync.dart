import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'bangumi_vault.dart';
import 'package:http/http.dart' as http;

import '../../store/local_store.dart';
import '../bangumi_collection.dart';

/// A link belongs to one K account on this device. Only direct user edits go
/// into the outbox. Neither a K cloud merge nor a Bangumi pull is a user edit.
class BangumiSync extends ChangeNotifier {
  BangumiSync({
    required this.favorites,
    required this.createApi,
    BangumiVault storage = const BangumiVault(),
  }) : _storage = storage;
  static final instance = BangumiSync(
    favorites: Store.favorites,
    createApi: () => BangumiCollectionApi(http.Client()),
  );
  final FavoritesStore favorites;
  final BangumiCollectionApi Function() createApi;
  final BangumiVault _storage;
  String? _scope;
  int _generation = 0;
  BangumiCollectionApi? _api;
  String _token = '';
  BangumiProfile? _profile;
  BangumiProfile? get profile => _profile;
  bool busy = false;
  String? error;
  DateTime? lastSync;
  final _entries = <int, FavEntry>{};
  final _pending = <int, FavEntry>{};
  final _hidden = <int, int>{};
  int get count => _entries.length;
  int get pending => _pending.length;
  Timer? _debounce;
  Future<void> _writes = Future.value();

  File? _cache(String scope, int id) {
    final dir = Store.dir;
    return dir == null ? null : File('${dir.path}/bgm-$scope-$id.json');
  }

  Future<void> _save() {
    final file = _cache(_scope!, _profile!.id);
    if (file == null) return Future.value();
    final data = jsonEncode({
      'entries': [for (final e in _entries.values) e.toJson()],
      'pending': _pending.keys.toList(),
      'hidden': _hidden.map((k, v) => MapEntry('$k', v)),
      'at': lastSync?.millisecondsSinceEpoch,
    });
    _writes = _writes
        .then((_) async {
          final tmp = File('${file.path}.tmp');
          await tmp.writeAsString(data, flush: true);
          await tmp.rename(file.path);
        })
        .catchError((Object _) {
          if (_scope != null &&
              _profile != null &&
              _cache(_scope!, _profile!.id)?.path == file.path) {
            error = '无法保存本机同步缓存，请检查可用空间。';
            notifyListeners();
          }
        });
    return _writes;
  }

  Future<void> _run(
    Future<void> Function(int, BangumiCollectionApi) job,
  ) async {
    if (busy || _scope == null) return;
    final generation = _generation;
    final api = _api = createApi();
    busy = true;
    error = null;
    notifyListeners();
    try {
      await job(generation, api);
    } catch (e) {
      if (generation != _generation) return;
      error = switch (e) {
        BangumiFailure() => e.message,
        FormatException() || TypeError() => 'Bangumi 返回的数据不完整，请稍后重试。',
        TimeoutException() ||
        http.ClientException() ||
        SocketException() => '连接 Bangumi 失败，请检查网络后重试。',
        _ => '无法完成同步，请检查设备的安全存储和网络。',
      };
    } finally {
      api.close();
      if (generation == _generation) {
        busy = false;
        _api = null;
        if (error == null && _pending.isNotEmpty) _schedulePush();
        notifyListeners();
      }
    }
  }

  Future<void> bind(String owner) async {
    final digest = sha256.convert(utf8.encode(owner));
    final scope = 'bgm_$digest';
    if (_scope == scope) return;
    _generation++;
    _api?.close();
    _debounce?.cancel();
    busy = false;
    _scope = scope;
    _reset();
    await _run((gen, api) async {
      final saved = await _storage.read(key: scope);
      if (saved == null || gen != _generation) return;
      final data = jsonDecode(saved) as Map;
      final BangumiProfile me = (
        id: data['id'] as int,
        username: data['username'] as String,
        name: data['name'] as String,
      );
      final file = _cache(scope, me.id);
      await _writes;
      if (gen != _generation) return;
      if (file != null && await file.exists()) {
        try {
          final snapshot = jsonDecode(await file.readAsString()) as Map;
          if (gen != _generation) return;
          final items = [
            for (final e in snapshot['entries'] as List)
              FavEntry.fromJson(e as Map<String, dynamic>),
          ];
          _entries.addEntries(items.map((e) => MapEntry(e.subject.id, e)));
          for (final id in snapshot['pending'] as List) {
            final item = _entries[id];
            if (item != null) _pending[id as int] = item;
          }
          for (final pair in (snapshot['hidden'] as Map).entries) {
            _hidden[int.parse(pair.key as String)] = pair.value as int;
          }
          if (snapshot['at'] is int) {
            lastSync = DateTime.fromMillisecondsSinceEpoch(
              snapshot['at'] as int,
            );
          }
        } catch (_) {
          // A failed read can also finish after a switch to a different account.
          if (gen != _generation) return;
          _entries.clear();
          _pending.clear();
          _hidden.clear();
        }
      }
      if (gen != _generation) return;
      _token = data['token'] as String;
      _profile = me;
      _publish();
      await _synchronize(gen, api);
    });
  }

  void _reset() {
    _profile = null;
    _token = '';
    lastSync = null;
    _pending.clear();
    _hidden.clear();
    _entries.clear();
    favorites.bindCollection(null, null);
  }

  void _publish() {
    favorites.bindCollection(_entries, _edited);
    notifyListeners();
  }

  Future<void> connect(String value) => _run((gen, api) async {
    final token = value.trim();
    final scope = _scope!;
    final me = await api.verify(token);
    if (gen != _generation) return;
    final remote = await api.fetch(token, me.username);
    if (gen != _generation) return;
    final old = _profile;
    await _storage.write(
      key: scope,
      value: jsonEncode({
        'id': me.id,
        'name': me.name,
        'username': me.username,
        'token': token,
      }),
    );
    if (gen != _generation) return;
    if (old != null && old.id != me.id) {
      _reset();
      await _deleteCache(scope, old.id);
      if (gen != _generation) return;
    }
    _token = token;
    _profile = me;
    await _merge(remote);
  });

  Future<void> _deleteCache(String scope, int id) async {
    final file = _cache(scope, id);
    await _writes;
    if (file != null && await file.exists()) await file.delete();
  }

  Future<void> disconnect() => _run((gen, _) async {
    final scope = _scope!;
    final id = _profile?.id;
    _debounce?.cancel();
    await _storage.delete(key: scope);
    if (gen != _generation) return;
    _reset();
    if (id != null) await _deleteCache(scope, id);
  });

  void _edited(int id, FavEntry? entry) {
    if (entry == null) {
      // The v0 API has no "none" type. Never send a made-up collection state.
      final old = _entries.remove(id);
      final pending = _pending.remove(id);
      if (old != null) {
        // A queued edit may never reach Bangumi. Use the next confirmed
        // server status as the baseline instead of the optimistic edit.
        _hidden[id] = pending == null ? old.status.code : 0;
      }
    } else {
      _hidden.remove(id);
      _pending[id] = entry;
      _entries[id] = entry;
    }
    unawaited(_save());
    notifyListeners();
    if (_pending.isNotEmpty) _schedulePush();
  }

  void _schedulePush() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 550), () {
      if (_pending.isNotEmpty) unawaited(_run(_push));
    });
  }

  Future<void> _push(int gen, BangumiCollectionApi api) async {
    while (gen == _generation && _pending.isNotEmpty) {
      final edit = _pending.entries.first;
      await api.setStatus(_token, edit.key, edit.value.status);
      if (gen != _generation) return;
      if (identical(_pending[edit.key], edit.value)) _pending.remove(edit.key);
      await _save();
      if (_pending.isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    }
  }

  Future<void> _merge(Map<int, FavEntry> remote) {
    _hidden.removeWhere(
      (id, status) =>
          !remote.containsKey(id) ||
          (status != 0 && remote[id]!.status.code != status),
    );
    _hidden.updateAll((id, _) => remote[id]!.status.code);
    remote.removeWhere((id, _) => _hidden.containsKey(id));
    _entries
      ..clear()
      ..addAll(remote)
      ..addAll(_pending);
    lastSync = DateTime.now();
    _publish();
    return _save();
  }

  Future<void> _synchronize(int gen, BangumiCollectionApi api) async {
    final me = await api.verify(_token);
    if (gen != _generation) return;
    if (me.id != _profile!.id) throw const BangumiFailure('账号已变更，请重新连接。');
    _profile = me;
    final remote = await api.fetch(_token, me.username);
    if (gen != _generation) return;
    await _merge(remote);
    await _push(gen, api);
  }

  Future<void> refresh({bool force = false}) async {
    if (_profile == null || busy) return;
    if (!force &&
        lastSync != null &&
        _pending.isEmpty &&
        DateTime.now().difference(lastSync!) < const Duration(minutes: 15)) {
      return;
    }
    await _run(_synchronize);
  }

  @override
  void dispose() {
    _generation++;
    _scope = null;
    _debounce?.cancel();
    _api?.close();
    super.dispose();
  }
}

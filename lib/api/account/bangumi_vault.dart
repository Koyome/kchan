import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class BangumiVault {
  const BangumiVault();
  static const _secure = FlutterSecureStorage();

  Future<String?> read({required String key}) => _secure.read(key: key);
  Future<void> write({required String key, required String value}) =>
      _secure.write(key: key, value: value);
  Future<void> delete({required String key}) => _secure.delete(key: key);
}

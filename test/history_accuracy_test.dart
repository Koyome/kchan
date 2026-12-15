import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/models.dart';
import 'package:kchan/store/local_store.dart';

Subject _subject(int id, {String name = 'Sousou no Frieren', String nameCn = '葬送的芙莉莲', String cover = ''}) =>
    Subject.fromJson(<String, dynamic>{
      'id': id,
      'name': name,
      'name_cn': nameCn,
      'images': cover.isEmpty ? <String, dynamic>{} : <String, dynamic>{'common': cover, 'large': cover},
    });

void main() {
  test('HistoryStore preserves metadata on push, updates recency on touchPosition, and rejects stale remote', () {
    final store = HistoryStore();
    store.push(HistoryEntry(
      subject: _subject(101, cover: 'https://img.example/101.jpg'),
      epId: 5001,
      epSort: 5,
      epName: '死者的幻影',
      sourceName: 'mutefun',
      pageUrl: 'https://www.mutedm.com/video/1/play/1/5',
      positionMs: 300000,
      durationMs: 1440000,
      watchedAt: 1000,
    ));
    store.push(HistoryEntry(
      subject: _subject(202, name: 'Bocchi', nameCn: '孤独摇滚！'),
      epId: 6001,
      epSort: 1,
      positionMs: 60000,
      durationMs: 1420000,
      watchedAt: 2000,
    ));
    expect(store.latestEntry?.subject.id, 202);

    // Re-pushing ep 5 with missing duration/cover preserves existing rich metadata.
    store.push(HistoryEntry(
      subject: _subject(101, nameCn: '', cover: ''),
      epId: 0,
      epSort: 5,
      epName: '',
      positionMs: 310000,
      durationMs: 0,
      watchedAt: 2500,
    ));
    final merged = store.entryOf(101, 5)!;
    expect(merged.durationMs, 1440000);
    expect(merged.epId, 5001);
    expect(merged.epName, '死者的幻影');
    expect(merged.subject.nameCn, '葬送的芙莉莲');
    expect(merged.subject.images.cover, 'https://img.example/101.jpg');

    // touchPosition promotes the actively watched anime to the top and clamps overflow.
    store.touchPosition(202, 1, 9999999, 1420000);
    expect(store.latestEntry?.subject.id, 202);
    expect(store.latestEntry?.positionMs, 1420000);
    expect(store.items.first.subject.id, 202);

    // Stale remote record cannot overwrite newer local progress.
    store.applyRemote(HistoryEntry(
      subject: _subject(202, nameCn: '孤独摇滚！'),
      epId: 6001,
      epSort: 1,
      positionMs: 10000,
      durationMs: 1420000,
      watchedAt: 1500,
    ));
    expect(store.entryOf(202, 1)?.positionMs, 1420000);
  });
}

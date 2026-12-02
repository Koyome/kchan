import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/pages/player_page.dart';

void main() {
  const rule = KazumiRule(
    api: '4',
    name: 'backup',
    baseURL: 'https://example.com/',
  );
  const episode = PlayerEpisodeOption(
    sort: 2,
    title: '第2集',
    pageUrl: 'https://example.com/second/2',
  );

  test('a failover keeps the chosen source and its episode lines', () {
    const lines = [
      PlayerLine(name: '线路1', episodes: [episode]),
      PlayerLine(name: '线路2', episodes: [episode]),
    ];
    final alternative = PlayerAlternative(
      rule: rule,
      sourceName: rule.name,
      pageUrl: episode.pageUrl,
      episodeTitle: episode.title,
      episodeSort: 2,
      lineIndex: 1,
      lines: lines,
    );
    expect(alternative.availableLines, same(lines));
    expect(alternative.availableLines[alternative.lineIndex].name, '线路2');
  });

  test('a backup without line metadata still exposes its playable episode', () {
    final alternative = PlayerAlternative(
      rule: rule,
      sourceName: rule.name,
      pageUrl: episode.pageUrl,
      episodeTitle: episode.title,
      episodeSort: 2,
    );
    final current = alternative.availableLines.single.episodes.single;
    expect(current.pageUrl, episode.pageUrl);
    expect(current.sort, episode.sort);
  });
}

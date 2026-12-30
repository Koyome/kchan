import 'package:flutter/material.dart';
import '../api/bangumi_comment_media.dart';

/// Text remains selectable by the surrounding selection area. Emotes sit
/// inline, while photos get a full line so they fit the player side panel.
class BangumiCommentContent extends StatelessWidget {
  const BangumiCommentContent(this.text, {super.key, this.style});
  final String text;
  final TextStyle? style;

  static final _media = RegExp(
    r'\([^()\r\n]{2,14}\)'
    r'|(?:\[url(?:=[^\]\r\n]{1,4096})?\])?\[(?:img|image)(?:=[\d ,xX*]{1,20})?\]([^\[\]]{1,4096})\[/(?:img|image)\](?:\[/url\])?'
    r'|\[(?:img|image)=((?:https?:)?//[^\]\r\n]{1,4096})\](?:\[/(?:img|image)\])?'
    r'|!\[[^\]\r\n]{0,120}\]\(((?:https?:)?//[^()\s]{1,4096})\)',
    caseSensitive: false,
  );

  @override
  Widget build(BuildContext context) {
    final spans = <InlineSpan>[];
    final blocks = <Widget>[];
    var offset = 0;
    void flush() {
      if (spans.isEmpty) return;
      blocks.add(Text.rich(TextSpan(children: List.of(spans)), style: style));
      spans.clear();
    }

    for (final hit in _media.allMatches(text)) {
      final code = hit[0]!;
      final url = hit[1] ?? hit[2] ?? hit[3];
      final path = url == null ? bangumiStickerPath(code) : null;
      if (url == null && path == null) continue;
      if (offset < hit.start) {
        spans.add(TextSpan(text: text.substring(offset, hit.start)));
      }
      offset = hit.end;
      if (path != null) {
        final large = path.contains('/musume/') || path.contains('/blake/');
        final size = large ? 70.0 : 21.0;
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Image(
              image: CommentImage(Uri.https('lain.bgm.tv', path)),
              width: size,
              height: size,
              fit: BoxFit.contain,
              semanticLabel: code,
              errorBuilder: (_, _, _) => Text(code, style: style),
            ),
          ),
        );
      } else {
        flush();
        final uri = commentImageUri(url!);
        blocks.add(uri == null ? Text('图片地址不可用', style: style) : _Photo(uri));
      }
    }
    if (offset == 0) return Text(text, style: style);
    if (offset < text.length) spans.add(TextSpan(text: text.substring(offset)));
    flush();
    return blocks.length == 1
        ? blocks.single
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: blocks,
          );
  }
}

class _Photo extends StatelessWidget {
  const _Photo(this.uri);
  final Uri uri;

  @override
  Widget build(BuildContext context) {
    final image = CommentImage(uri);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400, maxHeight: 220),
          child: Image(
            image: image,
            semanticLabel: '评论图片',
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) =>
                Text('图片暂时无法加载', style: Theme.of(context).textTheme.bodySmall),
            frameBuilder: (_, child, frame, _) {
              if (frame == null) {
                return const SizedBox(
                  height: 52,
                  child: Center(child: Icon(Icons.image_outlined)),
                );
              }
              return GestureDetector(
                onTap: () => showDialog<void>(
                  context: context,
                  barrierColor: Colors.black87,
                  builder: (ctx) => SafeArea(
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Positioned.fill(
                          child: InteractiveViewer(
                            maxScale: 5,
                            child: Image(image: image, fit: BoxFit.contain),
                          ),
                        ),
                        Positioned(
                          right: 8,
                          top: 8,
                          child: Material(
                            color: Colors.black54,
                            shape: const CircleBorder(),
                            child: IconButton(
                              tooltip: '关闭图片',
                              color: Colors.white,
                              onPressed: () => Navigator.of(ctx).pop(),
                              icon: const Icon(Icons.close_rounded),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                child: child,
              );
            },
          ),
        ),
      ),
    );
  }
}

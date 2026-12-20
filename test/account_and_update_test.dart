import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/account/account_api.dart';
import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/api/update_service.dart';
import 'package:kchan/pages/account/login_page.dart';
import 'package:kchan/theme.dart';
import 'package:kchan/widgets/danmaku_layer.dart';
import 'package:kchan/widgets/update_prompt.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('账号标识校验（纯数字 + 邮箱双模）', () {
    test('接受 5~15 位纯数字与标准邮箱，拒绝非法格式', () {
      expect(normalizeAccountId('12345'), '12345');
      expect(normalizeAccountId(' 13800138000 '), '13800138000');
      expect(normalizeAccountId('123456789012345'), '123456789012345');
      expect(isPureDigitsAccountId('2056415316'), isTrue);

      expect(normalizeAccountId('2056415316@QQ.COM'), '2056415316@qq.com');
      expect(isPureDigitsAccountId('2056415316@qq.com'), isFalse);

      expect(normalizeAccountId(''), isNull);
      expect(normalizeAccountId('1234'), isNull);
      expect(normalizeAccountId('1234567890123456'), isNull);
      expect(normalizeAccountId('not-an-email'), isNull);
      expect(normalizeAccountId('123abc'), isNull);
      expect(normalizeAccountId('a@b'), isNull);
    });

    test('AccountApi 遇到主节点 502 / 网络失败时自动切换备用节点完成登录', () async {
      final seenHosts = <String>[];
      final mock = MockClient((req) async {
        seenHosts.add(req.url.host);
        if (req.url.path == '/health') {
          return http.Response('{"ok":true,"service":"kchan-account"}', 200);
        }
        if (req.url.host == 'account.kchan.top') {
          return http.Response('Bad Gateway', 502);
        }
        return http.Response(
          jsonEncode({
            'ok': true,
            'token': 'tok_failover',
            'expiresAt': DateTime.now().add(const Duration(days: 30)).millisecondsSinceEpoch,
            'user': {
              'id': 'u-digits-1',
              'email': '13800138000',
              'name': '数字用户',
              'avatarVer': 0,
              'createdAt': 1000,
              'badge': '',
              'badgeLabel': '',
              'avatarFrame': '',
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      AccountApi.instance.setTestClient(mock, base: 'https://account.kchan.top');
      addTearDown(() => AccountApi.instance.setTestClient(null));

      final res = await AccountApi.instance.login(
        email: '13800138000',
        password: 'password123',
      );
      expect(res.token, 'tok_failover');
      expect(res.user.email, '13800138000');
      expect(seenHosts, containsAllInOrder(['account.kchan.top', 'me.kchan.top']));
      expect(AccountApi.instance.base, 'https://me.kchan.top');
    });
  });

  group('可选光学玻璃登录页（无强制登录拦截）', () {
    testWidgets('支持正常进入与返回主页面，并兼容深浅光学玻璃主题', (tester) async {
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: K.light(),
          darkTheme: K.dark(),
          themeMode: ThemeMode.dark,
          home: Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  navKey.currentState!.push(
                    MaterialPageRoute<bool>(
                      builder: (_) => const LoginPage(),
                    ),
                  );
                },
                child: const Text('OPEN_LOGIN'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('OPEN_LOGIN'), findsOneWidget);

      await tester.tap(find.text('OPEN_LOGIN'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }

      expect(find.byType(LoginPage), findsOneWidget);
      expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }

      expect(find.byType(LoginPage), findsNothing);
      expect(find.text('OPEN_LOGIN'), findsOneWidget);
    });
  });

  group('R2 快速更新清单与灵敏弹窗策略', () {
    test('UpdateService.parseManifest 按平台解析版本并过滤旧版', () {
      final manifest = <String, dynamic>{
        'version': '2.3.7',
        'tag': 'v2.3.7',
        'platforms': {
          'android': {
            'version': '2.3.7',
            'tag': 'v2.3.7',
            'assetName': 'Kchan-Android-v2.3.7-b83-universal.apk',
            'url': 'https://dl.kchan.top/Kchan-Android-v2.3.7-b83-universal.apk',
            'githubUrl': 'https://github.com/Koyome/kchan/releases/download/v2.3.7/Kchan-Android-v2.3.7-b83-universal.apk',
            'size': 62000000,
          },
          'ios': {
            'version': '2.3.7',
            'tag': 'v2.3.7',
            'assetName': 'Kchan-iOS-v2.3.7-b94_no_sign.ipa',
            'url': 'https://dl.kchan.top/Kchan-iOS-v2.3.7-b94_no_sign.ipa',
            'size': 36000000,
          },
          'windows': {
            'version': '2.3.7',
            'tag': 'v2.3.7',
            'assetName': 'Kchan-Windows-v2.3.7-Setup.exe',
            'url': 'https://dl.kchan.top/Kchan-Windows-v2.3.7-Setup.exe',
            'size': 43000000,
          },
        },
      };

      final android = UpdateService.parseManifest(
        manifest,
        current: '2.3.6',
        ios: false,
        windows: false,
      );
      expect(android?.version, '2.3.7');
      expect(android?.assetName, 'Kchan-Android-v2.3.7-b83-universal.apk');

      final ios = UpdateService.parseManifest(
        manifest,
        current: '2.3.6',
        ios: true,
        windows: false,
      );
      expect(ios?.assetName, 'Kchan-iOS-v2.3.7-b94_no_sign.ipa');

      final win = UpdateService.parseManifest(
        manifest,
        current: '2.3.6',
        ios: false,
        windows: true,
      );
      expect(win?.assetName, 'Kchan-Windows-v2.3.7-Setup.exe');

      expect(
        UpdateService.parseManifest(
          manifest,
          current: '2.3.7',
          ios: false,
          windows: false,
        ),
        isNull,
      );
    });

    test('UpdateService.check 优先走 R2 清单并解析新版本', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'version': '2.4.0',
            'tag': 'v2.4.0',
            'platforms': {
              'android': {
                'version': '2.4.0',
                'tag': 'v2.4.0',
                'assetName': 'Kchan-Android-v2.4.0-b99-universal.apk',
                'url': 'https://dl.kchan.top/Kchan-Android-v2.4.0-b99-universal.apk',
                'size': 60000000,
              },
            },
          }));
          await req.response.close();
        });

        final info = await UpdateService.check(
          current: '2.3.6',
          manifestUrl: 'http://127.0.0.1:${server.port}/latest.json',
          ios: false,
          windows: false,
        );
        expect(info, isNotNull);
        expect(info!.version, '2.4.0');
      }, _RealHttpOverrides());
    });

    test('版本感知弹窗节流：新版本发布立刻弹，同版本点稍后冷却 12 小时', () {
      const now = 1_700_000_000_000;
      const twoHoursAgo = now - 2 * 3600 * 1000;
      const thirteenHoursAgo = now - 13 * 3600 * 1000;

      // 同版本 2 小时前点过稍后 → 暂不打扰
      expect(
        shouldShowUpdatePromptForVersion(
          candidateVersion: '2.3.6',
          lastPromptedVersion: '2.3.6',
          lastPromptAtMs: twoHoursAgo,
          nowMs: now,
        ),
        isFalse,
      );

      // 刚发布 2.3.7，即使 2 小时前刚对 2.3.6 点过稍后 → 立刻弹出
      expect(
        shouldShowUpdatePromptForVersion(
          candidateVersion: '2.3.7',
          lastPromptedVersion: '2.3.6',
          lastPromptAtMs: twoHoursAgo,
          nowMs: now,
        ),
        isTrue,
      );

      // 同版本超过 12 小时 → 再次提醒
      expect(
        shouldShowUpdatePromptForVersion(
          candidateVersion: '2.3.6',
          lastPromptedVersion: '2.3.6',
          lastPromptAtMs: thirteenHoursAgo,
          nowMs: now,
        ),
        isTrue,
      );
    });
  });

  group('弹幕层隔离渲染防闪屏', () {
    testWidgets('DanmakuLayer 内建 RepaintBoundary 隔离视频层', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DanmakuLayer(
              entries: <DanmakuItem>[],
              positionMs: 0,
              style: DanmakuStyle(enabled: true),
            ),
          ),
        ),
      );
      await tester.pump();
      final boundary = find.descendant(
        of: find.byType(DanmakuLayer),
        matching: find.byType(RepaintBoundary),
      );
      expect(boundary, findsWidgets);
    });
  });
}

class _RealHttpOverrides extends HttpOverrides {}

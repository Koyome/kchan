import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:kchan/api/account/account_api.dart';
import 'package:kchan/api/account/account_service.dart';
import 'package:kchan/pages/account/profile_page.dart';
import 'package:kchan/widgets/account_avatar.dart';
import 'package:kchan/widgets/avatar_frame.dart';
import 'package:kchan/widgets/owner_badge.dart';

void main() {
  group('Avatar frames & remote identity badges', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      Account.instance.token = null;
      Account.instance.user = null;
      Account.instance.expiresAt = 0;
    });

    test('AccountUser parses and serializes badge, badgeLabel, and avatarFrame', () {
      const user = AccountUser(
        id: 'u1',
        email: 'member@example.com',
        name: '白露',
        avatarVer: 2,
        createdAt: 1700000000000,
        badge: 'pioneer',
        badgeLabel: 'K酱亲友团',
        avatarFrame: 'frost_crystal',
      );
      expect(user.isOwner, isFalse);
      expect(user.hasBadge, isTrue);
      expect(user.effectiveBadgeLabel, 'K酱亲友团');

      final roundTrip = AccountUser.fromJson(user.toJson());
      expect(roundTrip.badge, 'pioneer');
      expect(roundTrip.badgeLabel, 'K酱亲友团');
      expect(roundTrip.avatarFrame, 'frost_crystal');

      const ordinary = AccountUser(id: 'u2', email: 'normal@example.com', name: '普通用户');
      expect(ordinary.hasBadge, isFalse);
      expect(ordinary.effectiveBadgeLabel, '');

      const owner = AccountUser(id: 'u0', email: '2056415316@qq.com', name: 'Koyome', badge: 'owner');
      expect(owner.isOwner, isTrue);
      expect(owner.hasBadge, isTrue);
      expect(owner.effectiveBadgeLabel, '站长');
    });

    testWidgets('All 3 avatar frames and default render cleanly in light & dark themes', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness, useMaterial3: true),
            home: Scaffold(
              body: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  for (final spec in kAvatarFrames)
                    AccountAvatar(
                      size: 54,
                      nameFallback: 'K',
                      frameOverride: spec.id,
                    ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(AvatarFrameView), findsNWidgets(4));
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('Unverified user sees no identity certification row; remote-verified user sees badge & row', (tester) async {
      // 1. Unverified ordinary user: no badge, no 「身份认证」 row
      Account.instance.token = 'tok-ordinary';
      Account.instance.user = const AccountUser(
        id: 'u-normal',
        email: 'normal@example.com',
        name: '路人甲',
        badge: '',
        badgeLabel: '',
        avatarFrame: 'aperture',
      );
      Account.instance.expiresAt =
          DateTime.now().add(const Duration(days: 20)).millisecondsSinceEpoch;

      await tester.pumpWidget(
        const MaterialApp(home: AccountProfilePage()),
      );
      await tester.pump();

      expect(find.text('身份认证'), findsNothing);
      expect(find.byType(UserBadge), findsNothing);
      expect(find.text('主页头像框'), findsOneWidget);
      expect(find.text('胶片刻环'), findsOneWidget);

      // 2. Remote certification granted by owner -> immediately displays custom badge & 「身份认证」 row
      Account.instance.user = Account.instance.user!.copyWith(
        badge: 'partner',
        badgeLabel: '亲友团',
      );
      await tester.pumpWidget(
        const MaterialApp(home: AccountProfilePage()),
      );
      await tester.pump();

      expect(find.text('身份认证'), findsOneWidget);
      expect(find.text('亲友团（站长授予）'), findsOneWidget);
      expect(find.byType(UserBadge), findsOneWidget);
      expect(find.text('亲友团'), findsOneWidget);
    });

    testWidgets('Local user can switch avatar frame without login', (tester) async {
      await Account.instance.setAvatarFrame('vermilion_seal');
      expect(Account.instance.effectiveAvatarFrame, 'vermilion_seal');
      expect(avatarFrameById(Account.instance.effectiveAvatarFrame).name, '朱印墨环');

      await Account.instance.setAvatarFrame('');
      expect(Account.instance.effectiveAvatarFrame, '');
    });

    testWidgets('Avatar uses pure ClipOval and 12-char badge never overflows narrow screens', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      Account.instance.token = 'tok-long';
      Account.instance.user = const AccountUser(
        id: 'u-long',
        email: 'verylongemailaddress@example.com',
        name: '这是一个超级超级长的二次元测试昵称',
        badge: 'partner',
        badgeLabel: '超级无敌可爱K酱守护者呀',
        avatarFrame: 'vermilion_seal',
      );
      Account.instance.expiresAt =
          DateTime.now().add(const Duration(days: 10)).millisecondsSinceEpoch;

      await tester.pumpWidget(
        const MaterialApp(home: AccountProfilePage()),
      );
      await tester.pump();

      // ClipOval guarantees true 360-degree circle without border-inset flat edges
      expect(find.byType(ClipOval), findsWidgets);
      expect(find.byType(UserBadge), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

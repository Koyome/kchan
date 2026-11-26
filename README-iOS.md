# K酱 iOS 构建和安装

## 当前主版本

iPhone 和 iPad 当前主版本为 **V2.3.2 b51**，从 [K酱官网下载](https://kchan.top/)。

## 下载测试包

**V2.3.2 b58** 包含广告过滤、弹幕设置和观看足迹。播放页的「弹幕设置」可以切换倍速跟随、顶部与底部弹幕，也可以输入要屏蔽的关键词。「我的 → 观看足迹」显示实际看过的番剧与剧集数。

1. 登录 GitHub 上有测试仓库权限的账号，打开 [K酱 iOS Actions](https://github.com/Koyome/kchan-ios-ci/actions/workflows/ios.yml)。
2. 打开最近一次绿色构建，在页面底部下载 `Kchan-iOS-unsigned`。
3. 解压外层 ZIP，拿到文件名含版本号和构建号的 IPA。同目录的 `.sha256` 可用于校验。Windows 上可以运行 `Get-FileHash -Algorithm SHA256 .\Kchan-iOS-v2.3.2-b58_no_sign.ipa`。

需要重新构建时，在同一页面点 **Run workflow**，选 `main`，再点 **Run workflow**。流程用 GitHub 的 macOS runner 编译 iPhone 和 iPad 共用的 arm64 包，最低系统要求为 iOS 或 iPadOS 15。

## 在 Windows 上用自己的 Apple 账户签名

1. 从 [Sideloadly 官网](https://sideloadly.io/) 下载并安装 Windows 版。按它的 Windows 安装说明安装 Apple 官网版本的 iTunes 和 iCloud 组件。
2. 用数据线连接 iPhone 或 iPad，解锁设备，按提示点 **信任这台电脑**。在 Sideloadly 顶部确认选中的是该设备。
3. 把 IPA 拖到 Sideloadly，填入自己的 Apple 账户邮箱。在 **Advanced Options** 保留应用扩展，确保 **Remove App Extensions** 未勾选，再点 **Start**。按软件提示完成登录与双重认证。签名在你自己的电脑上操作。
4. 如果设备要求信任开发者，打开 **设置 → 通用 → VPN 与设备管理**，点自己的 Apple 账户并选择信任。如果要求开启开发者模式，打开 **设置 → 隐私与安全性 → 开发者模式**，按提示重启并确认。[Apple 开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)
5. 从桌面打开 **K酱**。免费 Apple 账户的签名有效期通常为 7 天。续签时用同一个 Apple 账户和同一个 Bundle ID，覆盖安装前保留原应用。也可以在 Sideloadly 中为该设备开启自动刷新。[Apple 免费开发签名限制](https://developer.apple.com/help/account/basics/about-your-developer-account/)

如果签名工具提示 Bundle ID 已被占用，可在 Sideloadly 的高级选项改成一个属于自己的唯一 ID，例如 `com.你的英文名.kchan`（替换为实际英文标识）。记住该 ID，后面升级和续签都沿用它。变更 Bundle ID 会让 iOS 把应用当作另一个应用安装。

## 测试包功能

首次测试优先确认启动、标签搜索和返回、线路解析、连续切集、续播和弹幕。测试包默认启用弹弹play 开放弹幕网络和 B 站弹幕，也可以在 **我的 → 设置 → 弹幕** 配置自己的弹弹play 凭证。[弹弹play 官网](https://www.dandanplay.com/)

开始播放后，下拉控制中心可以查看封面、剧集和进度，操作播放、暂停、上一集和下一集。在支持灵动岛的 iPhone 上长按灵动岛可展开播放栏。活动内按钮需要 iOS 17 或更新版本。退出播放器或播放结束且没有继续播放时，系统播放栏会清除。

播放器提供 AirPlay。DLNA 组播需要 Apple 的额外签名权限，此自签包默认关闭 DLNA。

构建与 IPA 封装方式参考 [Kazumi 的 iOS 发布流程](https://github.com/Predidit/Kazumi/blob/main/.github/workflows/release.yaml)。

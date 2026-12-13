import AVKit
import Flutter
import PhotosUI
import UIKit
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var originalBrightness: CGFloat?
  private var lastPlaybackBrightness: CGFloat?
  private weak var brightnessScreen: UIScreen?
  private var avatarResult: FlutterResult?
  private var resolver: PlaybackWebView?
  private var systemPlayback: IosSystemPlayback?

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    systemPlayback = IosSystemPlayback(messenger: messenger)
    FlutterMethodChannel(name: "me.koyome.kchan/account", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard call.method == "pickAvatar", let self else {
          result(FlutterMethodNotImplemented)
          return
        }
        self.pickAvatar(result)
      }
    FlutterMethodChannel(name: "me.koyome.kchan/brightness", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in self?.brightness(call, result) }
    FlutterMethodChannel(name: "me.koyome.kchan/ios_playback", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in self?.playback(call, result) }
    FlutterMethodChannel(name: "me.koyome.kchan/ios_resolver", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in self?.resolve(call, result) }
    let glassAvailable: Bool
    if #available(iOS 26.0, *),
       let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "KchanGlassNavigation") {
      registrar.register(GlassTabFactory(messenger: messenger), withId: "me.koyome.kchan/ios_tabs")
      registrar.register(GlassButtonFactory(messenger: messenger), withId: "me.koyome.kchan/ios_glass_button")
      glassAvailable = true
    } else {
      glassAvailable = false
    }
    FlutterMethodChannel(name: "me.koyome.kchan/ios_tabs", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        guard call.method == "isAvailable" else { result(FlutterMethodNotImplemented); return }
        result(glassAvailable)
      }
    engineBridge.pluginRegistry.registrar(forPlugin: "KchanAirPlay")?
      .register(AirPlayFactory(), withId: "me.koyome.kchan/airplay")
    NotificationCenter.default.addObserver(
      self, selector: #selector(didEnterBackground),
      name: UIApplication.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(didBecomeActive),
      name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  @objc private func didEnterBackground() {
    restoreBrightness()
    systemPlayback?.refreshActivity()
  }

  @objc private func didBecomeActive() {
    systemPlayback?.refreshActivity()
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    systemPlayback?.endOnTermination()
    super.applicationWillTerminate(application)
  }

  private var activeController: UIViewController? {
    let window = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
    var controller = window?.rootViewController
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }

  private var screen: UIScreen {
    activeController?.view.window?.windowScene?.screen ?? UIScreen.main
  }

  private func brightness(_ call: FlutterMethodCall, _ result: FlutterResult) {
    switch call.method {
    case "set":
      guard let args = call.arguments as? [String: Any], let value = args["value"] as? Double,
            value.isFinite else {
        result(false)
        return
      }
      let display = screen
      if brightnessScreen !== display { restoreBrightness() }
      // Keep any new system value chosen from Control Center.
      if originalBrightness == nil || lastPlaybackBrightness.map({ abs(display.brightness - $0) > 0.01 }) == true {
        originalBrightness = display.brightness
        brightnessScreen = display
      }
      display.brightness = min(1, max(0.01, value / 100))
      lastPlaybackBrightness = display.brightness
      result(true)
    case "get":
      result(Int((screen.brightness * 100).rounded()))
    case "reset":
      restoreBrightness()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @objc private func restoreBrightness() {
    if let originalBrightness {
      if let screen = brightnessScreen, let lastPlaybackBrightness,
         abs(screen.brightness - lastPlaybackBrightness) <= 0.01 {
        screen.brightness = originalBrightness
      }
      self.lastPlaybackBrightness = nil
      self.originalBrightness = nil
      brightnessScreen = nil
    }
  }

  private func playback(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "keepAwake":
      UIApplication.shared.isIdleTimerDisabled = call.arguments as? Bool ?? false
      result(nil)
    case "openWebPage":
      guard let raw = call.arguments as? String, let url = URL(string: raw),
            ["http", "https"].contains(url.scheme ?? ""), url.host != nil else {
        result(false)
        return
      }
      UIApplication.shared.open(url, options: [:]) { result($0) }
    case "supportsDLNA":
      result(InfoPlistMulticast.isEnabled)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func pickAvatar(_ result: @escaping FlutterResult) {
    guard avatarResult == nil, let controller = activeController else {
      result(nil)
      return
    }
    var config = PHPickerConfiguration()
    config.filter = .images
    config.selectionLimit = 1
    let picker = PHPickerViewController(configuration: config)
    picker.delegate = self
    avatarResult = result
    controller.present(picker, animated: true)
  }

  private func resolve(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    if call.method == "cancel" {
      if let id = call.arguments as? Int, resolver?.id == id {
        resolver?.finish(FlutterError(code: "cancelled", message: "解析已取消", details: nil))
      }
      result(nil)
      return
    }
    guard call.method == "resolve" else { result(FlutterMethodNotImplemented); return }
    guard let args = call.arguments as? [String: Any], let id = args["id"] as? Int,
          let url = networkURL(args["url"] as? String),
          let script = args["startScript"] as? String, let scan = args["scanScript"] as? String,
          let timeout = args["timeoutMs"] as? Int, let parent = activeController?.view else {
      result(FlutterError(code: "unavailable", message: "WKWebView 当前不可用", details: nil))
      return
    }
    resolver?.finish(FlutterError(code: "cancelled", message: "解析已取消", details: nil))
    let session = PlaybackWebView(id: id, script: script, scan: scan,
                                  adUrlMarkers: args["adUrlMarkers"] as? [String] ?? [],
                                  adHosts: args["adHosts"] as? [String] ?? [],
                                  signInProbe: args["signInProbe"] as? String) { [weak self] value in
      if self?.resolver?.id == id { self?.resolver = nil }
      result(value)
    }
    resolver = session
    session.start(url, referer: networkURL(args["referer"] as? String), in: parent, timeout: timeout)
  }
}

extension AppDelegate: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    let reply = avatarResult
    avatarResult = nil
    guard let provider = results.first?.itemProvider, let reply else {
      reply?(nil)
      return
    }
    provider.loadObject(ofClass: UIImage.self) { item, _ in
      DispatchQueue.main.async {
        guard let image = item as? UIImage, min(image.size.width, image.size.height) > 0 else {
          reply(nil)
          return
        }
        let scale = 256 / min(image.size.width, image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let avatar = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format)
          .image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            image.draw(in: CGRect(x: (256 - width) / 2, y: (256 - height) / 2,
                                  width: width, height: height))
          }
        reply(avatar.jpegData(compressionQuality: 0.88).map { FlutterStandardTypedData(bytes: $0) })
      }
    }
  }
}

private enum InfoPlistMulticast {
  static var isEnabled: Bool {
    Bundle.main.object(forInfoDictionaryKey: "KchanEnableDLNA") as? String == "YES"
  }
}

private final class AirPlayFactory: NSObject, FlutterPlatformViewFactory {
  func create(withFrame frame: CGRect, viewIdentifier id: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    AirPlayPicker(frame: frame)
  }
}

private final class AirPlayPicker: NSObject, FlutterPlatformView {
  private let picker: AVRoutePickerView

  init(frame: CGRect) {
    picker = AVRoutePickerView(frame: frame)
    picker.prioritizesVideoDevices = true
    picker.tintColor = .label
    picker.activeTintColor = .label
    picker.accessibilityLabel = "AirPlay"
  }

  func view() -> UIView { picker }
}

@available(iOS 26.0, *)
private final class GlassTabFactory: NSObject, FlutterPlatformViewFactory {
  let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) { self.messenger = messenger }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier id: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    GlassTabs(frame: frame, id: id, messenger: messenger, args: args)
  }
}

@available(iOS 26.0, *)
private final class GlassTabs: NSObject, FlutterPlatformView {
  private let channel: FlutterMethodChannel
  private let tabs: GlassTabBarView

  init(frame: CGRect, id: Int64, messenger: FlutterBinaryMessenger, args: Any?) {
    tabs = GlassTabBarView(frame: frame)
    channel = FlutterMethodChannel(name: "me.koyome.kchan/ios_tabs/\(id)",
                                   binaryMessenger: messenger)
    super.init()
    tabs.onSelect = { [weak self] index in
      self?.channel.invokeMethod("select", arguments: index)
    }
    update(args)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "update" else { result(FlutterMethodNotImplemented); return }
      self?.update(call.arguments)
      result(nil)
    }
  }

  deinit { channel.setMethodCallHandler(nil) }

  func view() -> UIView { tabs }

  private func update(_ args: Any?) {
    guard let args = args as? [String: Any], let index = args["index"] as? Int else { return }
    tabs.overrideUserInterfaceStyle = args["dark"] as? Bool == true ? .dark : .light
    tabs.select(index: index)
  }
}

@available(iOS 26.0, *)
final class GlassTabBarView: UIView, UITabBarDelegate {
  private static let entries = [
    ("推荐", "star", "star.fill"),
    ("放送", "calendar", "calendar"),
    ("搜索", "magnifyingglass", "magnifyingglass"),
    ("我的", "person.crop.circle", "person.crop.circle.fill"),
  ]
  private let tabBar = UITabBar()
  var onSelect: ((Int) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isOpaque = false
    backgroundColor = .clear

    let items = Self.entries.enumerated().map { index, entry in
      let item = UITabBarItem(title: entry.0, image: UIImage(systemName: entry.1),
                             selectedImage: UIImage(systemName: entry.2))
      item.tag = index
      item.accessibilityIdentifier = "kchan-tab-\(index)"
      return item
    }
    tabBar.setItems(items, animated: false)
    tabBar.itemPositioning = .fill
    tabBar.delegate = self
    tabBar.translatesAutoresizingMaskIntoConstraints = false
    addSubview(tabBar)
    // UIKit keeps its own height. The surrounding slot leaves room for the lifted lens.
    NSLayoutConstraint.activate([
      tabBar.leadingAnchor.constraint(equalTo: leadingAnchor),
      tabBar.trailingAnchor.constraint(equalTo: trailingAnchor),
      tabBar.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    select(index: 0)
  }

  required init?(coder: NSCoder) { return nil }

  func select(index: Int) {
    guard let items = tabBar.items, items.indices.contains(index),
          tabBar.selectedItem !== items[index] else { return }
    tabBar.selectedItem = items[index]
  }

  func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
    onSelect?(item.tag)
  }
}

private func networkURL(_ raw: String?, relativeTo base: URL? = nil) -> URL? {
  guard let raw, !raw.isEmpty, let url = URL(string: raw, relativeTo: base)?.absoluteURL,
        ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
        let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
    return nil
  }
  return url
}

@available(iOS 26.0, *)
private final class GlassButtonFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) { self.messenger = messenger }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier id: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    GlassButton(frame: frame, id: id, messenger: messenger, args: args)
  }
}

@available(iOS 26.0, *)
private final class GlassButton: NSObject, FlutterPlatformView {
  private let container: UIView

  init(frame: CGRect, id: Int64, messenger: FlutterBinaryMessenger, args: Any?) {
    let values = args as? [String: Any] ?? [:]
    let channel = FlutterMethodChannel(name: "me.koyome.kchan/ios_glass_button/\(id)",
                                       binaryMessenger: messenger)
    container = UIView(frame: frame)
    super.init()
    container.isOpaque = false
    container.backgroundColor = .clear
    container.overrideUserInterfaceStyle = values["dark"] as? Bool == true ? .dark : .light

    let glass = UIGlassEffect(style: .regular)
    glass.isInteractive = true
    let background = UIVisualEffectView(effect: glass)
    background.isOpaque = false
    background.layer.cornerRadius = 24
    background.layer.cornerCurve = .continuous
    background.clipsToBounds = true
    background.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(background)

    let button = UIButton(type: .custom)
    button.isOpaque = false
    button.backgroundColor = .clear
    button.tintColor = .label
    button.isEnabled = values["enabled"] as? Bool ?? true
    let image = UIImage(systemName: values["symbol"] as? String ?? "arrow.down")
    button.setImage(image?.withRenderingMode(.alwaysTemplate), for: .normal)
    button.setPreferredSymbolConfiguration(.init(pointSize: 17, weight: .semibold), forImageIn: .normal)
    if let caption = values["caption"] as? String {
      button.setTitle(" \(caption)", for: .normal)
      button.titleLabel?.font = UIFontMetrics(forTextStyle: .caption1)
        .scaledFont(for: .systemFont(ofSize: 13, weight: .semibold), maximumPointSize: 17)
      button.setTitleColor(.label, for: .normal)
      button.setTitleColor(.secondaryLabel, for: .highlighted)
    }
    button.accessibilityLabel = values["label"] as? String
    button.translatesAutoresizingMaskIntoConstraints = false
    let feedback = UIImpactFeedbackGenerator(style: .light)
    button.addAction(UIAction { _ in feedback.prepare() }, for: .touchDown)
    func menuElement(_ item: [String: Any]) -> UIMenuElement? {
      guard let title = item["title"] as? String else { return nil }
      let image = (item["symbol"] as? String).flatMap { UIImage(systemName: $0) }
      if let children = item["children"] as? [[String: Any]] {
        return UIMenu(title: title, image: image, children: children.compactMap(menuElement))
      }
      guard let id = item["id"] as? Int else { return nil }
      return UIAction(title: title, image: image,
                      state: item["selected"] as? Bool == true ? .on : .off) { _ in
        feedback.impactOccurred()
        channel.invokeMethod("selectMenu", arguments: id)
      }
    }
    let menuItems = (values["menu"] as? [[String: Any]] ?? []).compactMap(menuElement)
    if menuItems.isEmpty {
      button.addAction(UIAction { _ in
        feedback.impactOccurred()
        channel.invokeMethod("press", arguments: nil)
      }, for: .touchUpInside)
    } else {
      button.menu = UIMenu(children: menuItems)
      button.showsMenuAsPrimaryAction = true
      button.preferredMenuElementOrder = .fixed
    }
    background.contentView.addSubview(button)
    NSLayoutConstraint.activate([
      background.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      background.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      background.topAnchor.constraint(equalTo: container.topAnchor),
      background.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      button.leadingAnchor.constraint(equalTo: background.contentView.leadingAnchor),
      button.trailingAnchor.constraint(equalTo: background.contentView.trailingAnchor),
      button.topAnchor.constraint(equalTo: background.contentView.topAnchor),
      button.bottomAnchor.constraint(equalTo: background.contentView.bottomAnchor),
    ])
  }

  func view() -> UIView { container }
}

private final class PlaybackWebView: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
  private static let channels = ["KChanM3U8", "KChanMedia", "KChanScan"]
  private static let sefunHosts = ["www.7sefun.top", "7sefun.top"]
  private static let sefunLmmHosts = ["www.lmm21.com", "lmm21.com", "www.lmm85.com", "lmm85.com"]
  private static let moonciHosts = ["www.moonci.com", "moonci.com"]
  let id: Int
  private let scan: String
  private let adUrlMarkers: [String]
  private let adHosts: [String]
  private let signInProbe: String?
  private let webView: WKWebView
  private var xfdmPath: String?
  private var startsOnMoonci = false
  private var pendingMedia: DispatchWorkItem?
  private var pendingVideoElement = false
  private var pageHTTPError: (source: String, status: Int)?
  private var startsOnSefun = false
  private var sefunEpisodePath: String?
  private var sefunBackup: String?
  private var sefunNavigationOrigin: URL?
  private var userAgent = ""
  private var reply: FlutterResult?
  private var timer: Timer?
  private var deadline: DispatchWorkItem?

  init(id: Int, script: String, scan: String, adUrlMarkers: [String], adHosts: [String],
       signInProbe: String?, reply: @escaping FlutterResult) {
    self.id = id
    self.scan = scan
    self.adUrlMarkers = adUrlMarkers
    self.adHosts = adHosts
    self.signInProbe = signInProbe
    self.reply = reply
    let configuration = WKWebViewConfiguration()
    configuration.allowsInlineMediaPlayback = true
    configuration.mediaTypesRequiringUserActionForPlayback = []
    webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 260),
                        configuration: configuration)
    super.init()
    let content = webView.configuration.userContentController
    for channel in Self.channels { content.add(self, name: channel) }
    let bridge = Self.channels.map {
      "window.\($0) = window.webkit.messageHandlers.\($0);"
    }.joined(separator: "\n")
    content.addUserScript(WKUserScript(source: bridge + "\n" +
        "KChanScan.postMessage('UA:' + navigator.userAgent);\n" + script +
        "\ndocument.addEventListener('DOMContentLoaded', () => {\n" + scan + "\n});",
                                      injectionTime: .atDocumentStart, forMainFrameOnly: false))
    webView.navigationDelegate = self
    webView.alpha = 0.01
    webView.isUserInteractionEnabled = false
    webView.accessibilityElementsHidden = true
  }

  func start(_ url: URL, referer: URL?, in parent: UIView, timeout: Int) {
    xfdmPath = Self.isXfdmEpisode(url) ? url.path : nil
    startsOnMoonci = Self.moonciHosts.contains(url.host?.lowercased() ?? "")
    startsOnSefun = Self.sefunHosts.contains(url.host?.lowercased() ?? "") &&
      url.path.range(of: #"^/vodplay/\d+-\d+-\d+\.html$"#, options: .regularExpression) != nil
    if startsOnSefun { sefunEpisodePath = url.path }
    parent.insertSubview(webView, at: 0)
    var request = URLRequest(url: url)
    if startsOnSefun { request.cachePolicy = .reloadIgnoringLocalCacheData }
    if let referer { request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
    webView.load(request)
    if !scan.isEmpty || signInProbe != nil {
      timer = Timer.scheduledTimer(withTimeInterval: 1.25, repeats: true) { [weak self] _ in
        self?.probe()
      }
    }
    let deadline = DispatchWorkItem { [weak self] in
      guard let self else { return }
      if let error = self.pageHTTPError {
        self.finish(FlutterError(code: "source_http_error",
          message: "\(error.source) 播放页返回 HTTP \(error.status)", details: error.status))
      } else {
        self.finish(FlutterError(code: "timeout", message: "播放页暂未返回视频流", details: self.sefunBackup))
      }
    }
    self.deadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + Double(timeout) / 1000, execute: deadline)
  }

  func finish(_ value: Any?) {
    guard let reply else { return }
    self.reply = nil
    timer?.invalidate()
    deadline?.cancel()
    pendingMedia?.cancel()
    webView.stopLoading()
    webView.pauseAllMediaPlayback()
    webView.navigationDelegate = nil
    webView.removeFromSuperview()
    let content = webView.configuration.userContentController
    for channel in Self.channels { content.removeScriptMessageHandler(forName: channel) }
    reply(value)
  }

  private func probe() {
    if !scan.isEmpty { webView.evaluateJavaScript(scan, completionHandler: nil) }
    guard let signInProbe, let page = webView.url,
          page.scheme == "https", page.user == nil, (page.port ?? 443) == 443,
          let host = page.host?.lowercased() else { return }
    let mili = ["milimili.moe", "www.milimili.moe"].contains(host) && page.path == "/watch"
    let cyc = ["cycani.org", "www.cycani.org"].contains(host) &&
      page.path.range(of: #"^/anime/\d+/play/\d+/?$"#, options: .regularExpression) != nil
    guard mili || cyc else { return }
    webView.evaluateJavaScript(signInProbe) { [weak self] value, _ in
      guard let self, self.webView.url == page, value as? Bool == true else { return }
      self.finish(FlutterError(code: "source_login_required", message: nil, details: nil))
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    probe()
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    finish(FlutterError(code: "terminated", message: "WKWebView 已停止", details: nil))
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
               withError error: Error) {
    navigationFailed(error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    navigationFailed(error)
  }

  private func navigationFailed(_ error: Error) {
    guard (error as NSError).code != NSURLErrorCancelled else { return }
    finish(FlutterError(code: "navigation_failed", message: "播放页加载失败", details: nil))
  }

  private static func isXfdmEpisode(_ url: URL) -> Bool {
    url.host?.lowercased() == "next.xifanacg.com" &&
      url.path.range(of: #"^/anime/\d+/play/\d+/?$"#, options: .regularExpression) != nil
  }

  private static func sefunPlayerOrigin(_ page: URL?) -> URL? {
    guard let page, page.scheme == "https", page.port == nil || page.port == 443,
          let host = page.host?.lowercased() else { return nil }
    let lmmEpisode = sefunLmmHosts.contains(host) &&
      page.path.range(of: #"^/play/\d+_\d+_\d+\.html$"#, options: .regularExpression) != nil
    let lmmPlayer = host == "yun.92cj.com" && page.path == "/yunbox/"
    guard host == "dp.no3acg.com" ||
          lmmEpisode || lmmPlayer ||
          (sefunHosts.contains(host) && page.path.hasPrefix("/addons/dp/player/"))
    else { return nil }
    return URL(string: "https://\(host)/")
  }

  private func sourceThrottled(page: URL, retryAfter: Int?, playbackApi: Bool) {
    var details: [String: Any] = [
      "page": page.absoluteString,
      "playbackApi": playbackApi,
    ]
    details["retryAfter"] = retryAfter
    let label = playbackApi ? "稀饭播放接口" : "稀饭播放页"
    finish(FlutterError(code: "source_throttled", message: "\(label)返回 HTTP 429",
                        details: details))
  }

  private static func retryAfter(_ value: String?) -> Int? {
    guard let value else { return nil }
    if let seconds = Int(value) { return seconds }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
    return formatter.date(from: value).map { max(1, Int(ceil($0.timeIntervalSinceNow))) }
  }

  func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
               decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
    let mediaType = response.response.mimeType?.lowercased() ?? ""
    let hls = mediaType.contains("mpegurl")
    let playerOrigin = startsOnSefun ? Self.sefunPlayerOrigin(response.response.url) : nil
    if let playerOrigin { sefunNavigationOrigin = playerOrigin }
    if let http = response.response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
       !startsOnSefun || sefunNavigationOrigin != nil,
       let url = http.url, hls || mediaType.hasPrefix("video/"),
       acceptsMedia(url, hls: hls, mediaType: mediaType) {
      decisionHandler(.cancel)
      report(url, referer: startsOnSefun ? sefunNavigationOrigin : webView.url,
             hls: hls, mediaType: mediaType, verified: true)
    } else if response.isForMainFrame, let http = response.response as? HTTPURLResponse,
              let url = http.url, Self.isXfdmEpisode(url), http.statusCode >= 400 {
      decisionHandler(.cancel)
      if http.statusCode == 429 {
        sourceThrottled(page: url,
                        retryAfter: Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After")),
                        playbackApi: false)
      } else {
        let code = http.statusCode >= 500 ? "navigation_failed" : "source_http_error"
        finish(FlutterError(code: code, message: "播放页返回 HTTP \(http.statusCode)",
                            details: nil))
      }
    } else if let http = response.response as? HTTPURLResponse,
              let host = http.url?.host?.lowercased(),
              (response.isForMainFrame && Self.moonciHosts.contains(host)) ||
                (startsOnSefun && (response.isForMainFrame || playerOrigin != nil)) {
      let source = startsOnSefun ? "七色番" : "MoonCI"
      if http.statusCode == 403 && response.canShowMIMEType && mediaType == "text/html" {
        // The site's page can complete its own normal navigation after this response.
        pageHTTPError = (source, http.statusCode)
        decisionHandler(.allow)
      } else if http.statusCode >= 400 {
        decisionHandler(.cancel)
        let retryable = http.statusCode >= 500 || (startsOnSefun && http.statusCode == 408)
        finish(FlutterError(code: retryable ? "navigation_failed" : "source_http_error",
                            message: "\(source) 播放页返回 HTTP \(http.statusCode)", details: http.statusCode))
      } else {
        if (200..<300).contains(http.statusCode) { pageHTTPError = nil }
        decisionHandler(.allow)
      }
    } else {
      decisionHandler(.allow)
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    let url = action.request.url
    // Keep an unrelated top-level redirect from replacing the episode.
    if action.targetFrame?.isMainFrame == true, let page = url {
      if let selected = sefunEpisodePath, page.path.hasPrefix("/vodplay/"), page.path != selected {
        decisionHandler(.cancel)
        return
      }
      if let expected = xfdmPath, Self.isXfdmEpisode(page), page.path != expected {
        decisionHandler(.cancel)
        return
      }
    }
    if startsOnSefun, action.targetFrame?.isMainFrame == true,
       let page = networkURL(url?.absoluteString),
       !Self.sefunHosts.contains(page.host?.lowercased() ?? ""),
       Self.sefunPlayerOrigin(page) == nil {
      decisionHandler(.cancel)
      return
    }
    if xfdmPath != nil, action.targetFrame?.isMainFrame == true,
       url?.host?.lowercased() == "tiktok.naooo.vip" {
      decisionHandler(.cancel)
      return
    }
    let allowed = networkURL(url?.absoluteString) != nil ||
      ["about", "blob", "data"].contains(url?.scheme ?? "")
    decisionHandler(allowed ? .allow : .cancel)
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    let frame = message.frameInfo
    let frameURL = frame.request.url
    let page = frameURL ?? webView.url
    let origin = frame.securityOrigin
    let sefunReferer = startsOnSefun && origin.host.lowercased() == frameURL?.host?.lowercased()
      ? Self.sefunPlayerOrigin(frameURL) : nil
    if message.name == "KChanMedia", let media = message.body as? [String: Any] {
      let xfdm = media["xfdmPlayback"] as? Bool == true || media["xfdmStatus"] != nil ||
        media["xfdmUnavailable"] as? Bool == true
      var referer = page
      if startsOnSefun {
        // Only the selected main document may supply catalog links. Dart also
        // checks the series, episode, scheme, host and different road number.
        if let backup = media["sefunBackup"] as? String {
          if frame.isMainFrame, let main = frameURL,
             main.scheme == "https", main.path == sefunEpisodePath,
             Self.sefunHosts.contains(origin.host.lowercased()),
             origin.host.lowercased() == main.host?.lowercased(),
             media["page"] as? String == main.absoluteString,
             let alternate = networkURL(backup), alternate.host == main.host {
            sefunBackup = alternate.absoluteString
          }
          return
        }
        guard let sefunReferer else { return }
        if media["sefun"] as? Bool == true && media["unavailable"] as? Bool == true {
          if pendingMedia == nil {
            finish(FlutterError(code: "sefun_player_error", message: "七色番播放器暂未返回本集视频",
                                details: sefunBackup))
          }
          return
        }
        referer = sefunReferer
      }
      if xfdm {
        guard message.frameInfo.securityOrigin.host.lowercased() == "next.xifanacg.com",
              let playerPage = networkURL(media["page"] as? String),
              Self.isXfdmEpisode(playerPage),
              (frame.isMainFrame && xfdmPath == playerPage.path) ||
                (frameURL?.host == playerPage.host && frameURL?.path == playerPage.path &&
                 (xfdmPath == nil || xfdmPath == playerPage.path)) else { return }
        if media["xfdmUnavailable"] as? Bool == true {
          if pendingMedia == nil {
            finish(FlutterError(code: "direct_media_error", message: "稀饭暂未返回本集可用的视频地址",
                                details: nil))
          }
          return
        }
        if let status = media["xfdmStatus"] as? Int, status >= 400 {
          if status == 429 {
            sourceThrottled(page: playerPage, retryAfter: media["retryAfter"] as? Int,
                            playbackApi: true)
          } else {
            let code = status == 408 || status >= 500 ? "navigation_failed" : "source_http_error"
            finish(FlutterError(code: code, message: "稀饭播放接口返回 HTTP \(status)", details: status))
          }
          return
        }
        referer = playerPage
      }
      if let type = (media["type"] as? String)?.lowercased(),
         let url = networkURL(media["url"] as? String, relativeTo: referer),
         type.contains("mpegurl") || type.hasPrefix("video/") {
        let redirected = media["redirected"] as? Bool == true
        let expiry = xfdm ? media["expiresAtMs"] as? Int
          : (redirected ? Int(Date().timeIntervalSince1970 * 1000) + 45000 : nil)
        report(url, referer: referer, hls: type.contains("mpegurl"), mediaType: type,
               verified: media["verified"] as? Bool == true,
               videoElement: media["videoElement"] as? Bool == true,
               issued: xfdm, expiresAtMs: expiry)
      }
      return
    }
    guard let text = message.body as? String else { return }
    if message.name == "KChanScan", text.hasPrefix("UA:") {
      if message.frameInfo.isMainFrame, userAgent.isEmpty {
        userAgent = String(text.dropFirst(3)).components(separatedBy: .newlines)[0]
      }
      return
    }
    if startsOnSefun && (sefunReferer == nil || message.name != "KChanM3U8") { return }
    for value in text.split(whereSeparator: \.isNewline) {
      guard let url = networkURL(value.trimmingCharacters(in: .whitespaces), relativeTo: page)
      else { continue }
      let candidates = [url] + (URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems ?? [])
        .filter { ["url", "src", "video", "v"].contains($0.name) }
        .compactMap { networkURL($0.value, relativeTo: page) }
      for candidate in candidates {
        let path = candidate.path.lowercased()
        if message.name == "KChanM3U8" || path.hasSuffix(".m3u8") ||
           [".mp4", ".m4v", ".mov"].contains(where: path.hasSuffix) {
          if report(candidate, referer: sefunReferer ?? page,
                    hls: message.name == "KChanM3U8" || path.hasSuffix(".m3u8")) { return }
        }
      }
    }
  }

  private func acceptsMedia(_ url: URL, hls: Bool, mediaType: String?) -> Bool {
    guard networkURL(url.absoluteString) != nil else { return false }
    let path = url.path.lowercased()
    guard hls || (!path.hasSuffix(".m4s") && url.lastPathComponent.lowercased() != "init.mp4")
    else { return false }
    let isMP4 = !hls && !path.hasSuffix(".m3u8") &&
      (["video/mp4", "video/x-m4v", "video/quicktime"].contains(mediaType ?? "") ||
        [".mp4", ".m4v", ".mov"].contains(where: path.hasSuffix))
    if isMP4 {
      let host = url.host?.lowercased() ?? ""
      return !path.contains("/advideolp/") &&
        !adHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
    let address = url.absoluteString.lowercased()
    return !adUrlMarkers.contains(where: address.contains) &&
      !["/banner/", "/sponsor/"].contains(where: path.contains)
  }

  @discardableResult private func report(_ url: URL, referer: URL?, hls: Bool,
                                         mediaType: String? = nil,
                                         verified: Bool = false, videoElement: Bool = false,
                                         issued: Bool = false, expiresAtMs: Int? = nil) -> Bool {
    guard acceptsMedia(url, hls: hls, mediaType: mediaType) else { return false }
    var result: [String: Any] = [
      "url": url.absoluteString, "referer": referer?.absoluteString ?? "",
      "hls": hls, "type": hls ? "application/x-mpegURL" : (mediaType ?? "video/mp4"),
      "userAgent": userAgent, "verified": verified
    ]
    if let expiresAtMs { result["expiresAtMs"] = expiresAtMs }
    if issued { result["issued"] = true }
    if startsOnSefun && videoElement && Self.sefunHosts.contains(referer?.host ?? "") {
      result["siteVideoElement"] = true
    }
    if (startsOnMoonci || startsOnSefun || xfdmPath != nil) && !verified && !issued {
      if pendingMedia != nil && (pendingVideoElement || !videoElement) { return true }
      pendingMedia?.cancel()
      pendingVideoElement = videoElement
      let candidate = result
      let job = DispatchWorkItem { [weak self] in self?.finish(candidate) }
      pendingMedia = job
      // The Dart media check is still required for these unverified URLs.
      let progressiveVideo = videoElement && xfdmPath == nil && !hls &&
        ["video/mp4", "video/x-m4v", "video/quicktime"].contains(mediaType ?? "")
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(progressiveVideo ? 200 : 850),
                                    execute: job)
    } else {
      finish(result)
    }
    return true
  }
}

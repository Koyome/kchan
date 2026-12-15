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
    tabs.onPillLayout = { [weak self] pillRect, viewSize in
      self?.channel.invokeMethod("layout", arguments: [
        "left": Double(pillRect.minX),
        "top": Double(pillRect.minY),
        "width": Double(pillRect.width),
        "height": Double(pillRect.height),
        "viewWidth": Double(viewSize.width),
        "viewHeight": Double(viewSize.height),
      ])
    }
    update(args)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "update":
        self.update(call.arguments)
        result(nil)
      case "snowDrift":
        self.applySnowDrift(call.arguments)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit { channel.setMethodCallHandler(nil) }

  func view() -> UIView { tabs }

  private func update(_ args: Any?) {
    guard let args = args as? [String: Any], let index = args["index"] as? Int else { return }
    let isDark = args["dark"] as? Bool == true
    let snowEnabled = args["snow"] as? Bool ?? false
    tabs.overrideUserInterfaceStyle = isDark ? .dark : .light
    tabs.select(index: index)
    tabs.setSnowEnabled(snowEnabled, dark: isDark)
  }

  private func applySnowDrift(_ args: Any?) {
    if let typed = args as? FlutterStandardTypedData, typed.type == .float32 {
      let count = typed.data.count / MemoryLayout<Float>.size
      guard count >= 4 else { return }
      var heights = [CGFloat]()
      heights.reserveCapacity(count)
      typed.data.withUnsafeBytes { raw in
        let ptr = raw.bindMemory(to: Float.self)
        for i in 0..<count {
          heights.append(CGFloat(ptr[i]))
        }
      }
      tabs.updateSnowDrift(heights)
    } else if let list = args as? [NSNumber], list.count >= 4 {
      tabs.updateSnowDrift(list.map { CGFloat($0.doubleValue) })
    }
  }
}

/// 基于 iOS 26 公开 `UIGlassEffect` API 构建的原生液态玻璃底部导航栏。
///
/// 整块导航栏只有一个真实液态玻璃胶囊（不再包裹黑盒 `UITabBar`），因此：
/// - 胶囊坐标与圆角 100% 精确可控，无任何错位或重影；
/// - 窗花冰封层直接嵌在 `UIVisualEffectView.contentView` 内，随胶囊圆角天然裁切；
/// - 粉雪堆叠层像素级贴合胶囊顶弧与左右圆角肩部；
/// - 支持点击切换与左右滑动跟手切换 Tab（配系统轻触觉反馈）。
@available(iOS 26.0, *)
final class GlassTabBarView: UIView {
  private static let entries: [(title: String, icon: String, selectedIcon: String)] = [
    ("推荐", "star", "star.fill"),
    ("放送", "calendar", "calendar"),
    ("搜索", "magnifyingglass", "magnifyingglass"),
    ("我的", "person.crop.circle", "person.crop.circle.fill"),
  ]

  private let glassView: UIVisualEffectView
  private let selectionPill = UIView()
  private let frostView = GlassTabFrostView()
  private let snowView = GlassTabSnowView()
  private let stackView = UIStackView()
  private var itemButtons: [GlassTabItemButton] = []

  private let feedback = UISelectionFeedbackGenerator()
  private var selectedIndex: Int = 0
  private var dragHoverIndex: Int?
  private var lastReportedPill: CGRect = .zero
  private var lastReportedSize: CGSize = .zero
  private var snowEnabled = false
  private var isDarkTheme = false

  var onSelect: ((Int) -> Void)?
  var onPillLayout: ((CGRect, CGSize) -> Void)?

  override init(frame: CGRect) {
    let effect = UIGlassEffect(style: .regular)
    effect.isInteractive = true
    glassView = UIVisualEffectView(effect: effect)
    super.init(frame: frame)

    isOpaque = false
    backgroundColor = .clear
    clipsToBounds = false

    glassView.isOpaque = false
    glassView.layer.cornerCurve = .continuous
    glassView.clipsToBounds = true
    addSubview(glassView)

    // 1. 窗花冰封层：直接嵌在真实液态玻璃 contentView 内部，严丝合缝且不遮挡文字图标
    frostView.isUserInteractionEnabled = false
    frostView.isHidden = true
    frostView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    glassView.contentView.addSubview(frostView)

    // 2. 选中胶囊高亮指示器（位于图标之下、窗花之上）
    selectionPill.isUserInteractionEnabled = false
    selectionPill.layer.cornerCurve = .continuous
    glassView.contentView.addSubview(selectionPill)

    // 3. 四个原生 Tab 按钮
    stackView.axis = .horizontal
    stackView.distribution = .fillEqually
    stackView.alignment = .fill
    stackView.spacing = 0
    glassView.contentView.addSubview(stackView)

    for (index, entry) in Self.entries.enumerated() {
      let btn = GlassTabItemButton(
        title: entry.title,
        symbol: entry.icon,
        selectedSymbol: entry.selectedIcon
      )
      btn.tag = index
      btn.accessibilityIdentifier = "kchan-tab-\(index)"
      btn.addTarget(self, action: #selector(handleTap(_:)), for: .touchUpInside)
      itemButtons.append(btn)
      stackView.addArrangedSubview(btn)
    }

    // 支持在液态玻璃胶囊上左右滑动切换 Tab
    let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    pan.cancelsTouchesInView = false
    glassView.addGestureRecognizer(pan)

    // 4. 粉雪层：直接堆叠在真实液态玻璃胶囊顶缘并贴合左右圆角肩部
    snowView.isUserInteractionEnabled = false
    snowView.isHidden = true
    addSubview(snowView)

    updateVisualStyles()
    select(index: 0)
  }

  required init?(coder: NSCoder) { return nil }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 10, bounds.height > 10 else { return }

    let pill = computedGlassPillRect()
    glassView.frame = pill
    glassView.layer.cornerRadius = pill.height * 0.5
    frostView.frame = glassView.contentView.bounds

    let contentInset: CGFloat = 4
    let inner = glassView.contentView.bounds.insetBy(dx: contentInset, dy: contentInset)
    stackView.frame = inner
    positionSelectionPill(for: dragHoverIndex ?? selectedIndex, animated: false)

    // 粉雪层锚定在同一块真实胶囊的精确顶边，零偏移
    let headRoom = min(max(14, pill.minY), 24)
    let shoulderDrop = min(14, pill.height * 0.30)
    let snowFrame = CGRect(
      x: pill.minX,
      y: max(0, pill.minY - headRoom),
      width: pill.width,
      height: headRoom + shoulderDrop
    )
    snowView.frame = snowFrame
    snowView.configureGeometry(
      pillTopLocalY: pill.minY - snowFrame.minY,
      capsuleRadius: pill.height * 0.5
    )
    bringSubviewToFront(snowView)

    let moved = abs(pill.minX - lastReportedPill.minX) > 0.5
      || abs(pill.minY - lastReportedPill.minY) > 0.5
      || abs(pill.width - lastReportedPill.width) > 0.5
      || abs(pill.height - lastReportedPill.height) > 0.5
      || abs(bounds.width - lastReportedSize.width) > 0.5
      || abs(bounds.height - lastReportedSize.height) > 0.5
    if moved {
      lastReportedPill = pill
      lastReportedSize = bounds.size
      onPillLayout?(pill, bounds.size)
    }
  }

  private func computedGlassPillRect() -> CGRect {
    let marginX = min(20, max(12, bounds.width * 0.048))
    let maxPillW: CGFloat = 420
    let pillW = min(max(0, bounds.width - marginX * 2), maxPillW)
    let pillX = (bounds.width - pillW) * 0.5
    let pillH: CGFloat = 62
    // 略偏下留足上方 26~27pt 空间给自然积雪丘，同时底部留足圆角阴影余量
    let pillY = max(16, (bounds.height - pillH) * 0.5 + 4)
    return CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
  }

  func select(index: Int) {
    guard itemButtons.indices.contains(index) else { return }
    let changed = selectedIndex != index
    selectedIndex = index
    for (i, btn) in itemButtons.enumerated() {
      btn.setActive(i == index, dark: isDarkTheme)
    }
    if bounds.width > 10 {
      positionSelectionPill(for: index, animated: changed && window != nil)
    }
  }

  func setSnowEnabled(_ enabled: Bool, dark: Bool) {
    let changed = (snowEnabled != enabled) || (isDarkTheme != dark)
    snowEnabled = enabled
    isDarkTheme = dark
    frostView.isHidden = !enabled
    snowView.isHidden = !enabled
    if changed {
      updateVisualStyles()
      frostView.setDark(dark)
      snowView.setDark(dark)
      for (i, btn) in itemButtons.enumerated() {
        btn.setActive(i == selectedIndex, dark: dark)
      }
    }
  }

  func updateSnowDrift(_ heights: [CGFloat]) {
    snowView.updateHeights(heights)
  }

  private func updateVisualStyles() {
    selectionPill.backgroundColor = isDarkTheme
      ? UIColor.white.withAlphaComponent(0.14)
      : UIColor.black.withAlphaComponent(0.075)
    selectionPill.layer.borderWidth = 0.5
    selectionPill.layer.borderColor = (isDarkTheme
      ? UIColor.white.withAlphaComponent(0.16)
      : UIColor.white.withAlphaComponent(0.65)).cgColor
  }

  private func positionSelectionPill(for index: Int, animated: Bool) {
    let inner = stackView.frame
    guard inner.width > 4, inner.height > 4, !itemButtons.isEmpty else { return }
    let count = CGFloat(itemButtons.count)
    let slotW = inner.width / count
    let target = CGRect(
      x: inner.minX + slotW * CGFloat(index),
      y: inner.minY,
      width: slotW,
      height: inner.height
    )
    let apply = {
      self.selectionPill.frame = target
      self.selectionPill.layer.cornerRadius = target.height * 0.5
    }
    if animated {
      UIView.animate(
        withDuration: 0.30,
        delay: 0,
        usingSpringWithDamping: 0.78,
        initialSpringVelocity: 0.4,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: apply
      )
    } else {
      apply()
    }
  }

  @objc private func handleTap(_ sender: GlassTabItemButton) {
    let target = sender.tag
    guard itemButtons.indices.contains(target) else { return }
    if target != selectedIndex {
      feedback.selectionChanged()
      select(index: target)
      onSelect?(target)
    }
  }

  @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
    let inner = stackView.frame
    guard inner.width > 4, !itemButtons.isEmpty else { return }
    let locX = gesture.location(in: glassView.contentView).x
    let raw = Int(floor(((locX - inner.minX) / inner.width) * CGFloat(itemButtons.count)))
    let clamped = max(0, min(itemButtons.count - 1, raw))

    switch gesture.state {
    case .began:
      feedback.prepare()
      dragHoverIndex = clamped
      positionSelectionPill(for: clamped, animated: true)
    case .changed:
      if dragHoverIndex != clamped {
        dragHoverIndex = clamped
        feedback.selectionChanged()
        positionSelectionPill(for: clamped, animated: true)
      }
    case .ended:
      dragHoverIndex = nil
      if clamped != selectedIndex {
        select(index: clamped)
        onSelect?(clamped)
      } else {
        positionSelectionPill(for: selectedIndex, animated: true)
      }
    default:
      dragHoverIndex = nil
      positionSelectionPill(for: selectedIndex, animated: true)
    }
  }
}

@available(iOS 26.0, *)
private final class GlassTabItemButton: UIControl {
  private let symbol: String
  private let selectedSymbol: String
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private var active = false

  init(title: String, symbol: String, selectedSymbol: String) {
    self.symbol = symbol
    self.selectedSymbol = selectedSymbol
    super.init(frame: .zero)

    isOpaque = false
    backgroundColor = .clear
    isAccessibilityElement = true
    accessibilityLabel = title
    accessibilityTraits = .button

    iconView.contentMode = .scaleAspectFit
    iconView.isUserInteractionEnabled = false

    titleLabel.text = title
    titleLabel.textAlignment = .center
    titleLabel.font = UIFontMetrics(forTextStyle: .caption2)
      .scaledFont(for: .systemFont(ofSize: 10.5, weight: .medium), maximumPointSize: 13)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.isUserInteractionEnabled = false

    addSubview(iconView)
    addSubview(titleLabel)
  }

  required init?(coder: NSCoder) { return nil }

  override func layoutSubviews() {
    super.layoutSubviews()
    let w = bounds.width
    let h = bounds.height
    let iconSize: CGFloat = 21
    let labelH = min(15, ceil(titleLabel.intrinsicContentSize.height))
    let gap: CGFloat = 2.5
    let totalH = iconSize + gap + labelH
    let topY = max(4, (h - totalH) * 0.5)
    iconView.frame = CGRect(x: (w - iconSize) * 0.5, y: topY, width: iconSize, height: iconSize)
    titleLabel.frame = CGRect(x: 2, y: topY + iconSize + gap, width: max(0, w - 4), height: labelH)
  }

  func setActive(_ isActive: Bool, dark: Bool) {
    active = isActive
    let name = isActive ? selectedSymbol : symbol
    let weight: UIImage.SymbolWeight = isActive ? .semibold : .regular
    let config = UIImage.SymbolConfiguration(pointSize: 18, weight: weight)
    iconView.image = UIImage(systemName: name, withConfiguration: config)?
      .withRenderingMode(.alwaysTemplate)
    let color: UIColor = isActive
      ? (dark ? UIColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 1.0) : UIColor(red: 0.08, green: 0.11, blue: 0.15, alpha: 1.0))
      : (dark ? UIColor.white.withAlphaComponent(0.62) : UIColor.black.withAlphaComponent(0.56))
    iconView.tintColor = color
    titleLabel.textColor = color
    titleLabel.font = UIFontMetrics(forTextStyle: .caption2)
      .scaledFont(for: .systemFont(ofSize: 10.5, weight: isActive ? .semibold : .medium), maximumPointSize: 13)
    if isActive {
      accessibilityTraits.insert(.selected)
    } else {
      accessibilityTraits.remove(.selected)
    }
  }

  override var isHighlighted: Bool {
    didSet {
      UIView.animate(withDuration: 0.12) {
        self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.94, y: 0.94) : .identity
      }
    }
  }
}

/// 原生液态玻璃胶囊上的静态窗花冰封层（只在尺寸或深浅色变化时重绘一次，零耗电）。
@available(iOS 26.0, *)
private final class GlassTabFrostView: UIView {
  private var isDark = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    isOpaque = false
    backgroundColor = .clear
    contentMode = .redraw
  }

  required init?(coder: NSCoder) { return nil }

  func setDark(_ dark: Bool) {
    guard isDark != dark else { return }
    isDark = dark
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    guard let ctx = UIGraphicsGetCurrentContext(), rect.width > 10, rect.height > 10 else { return }
    let w = rect.width
    let h = rect.height
    let cs = CGColorSpaceCreateDeviceRGB()

    // 1. 左右圆角边渗入的冰霜薄雾（中间四个图标保持完全通透）
    let rightColors: [CGColor] = isDark
      ? [
          UIColor(red: 0.80, green: 0.89, blue: 0.99, alpha: 0.24).cgColor,
          UIColor(red: 0.61, green: 0.76, blue: 0.91, alpha: 0.11).cgColor,
          UIColor.clear.cgColor,
        ]
      : [
          UIColor(red: 0.71, green: 0.83, blue: 0.94, alpha: 0.36).cgColor,
          UIColor(red: 0.82, green: 0.90, blue: 0.97, alpha: 0.16).cgColor,
          UIColor.clear.cgColor,
        ]
    if let grad = CGGradient(colorsSpace: cs, colors: rightColors as CFArray, locations: [0, 0.48, 1]) {
      let c = CGPoint(x: w * 0.96, y: h * 0.38)
      ctx.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: w * 0.26, options: [])
    }

    let leftColors: [CGColor] = isDark
      ? [
          UIColor(red: 0.77, green: 0.88, blue: 0.98, alpha: 0.20).cgColor,
          UIColor(red: 0.56, green: 0.72, blue: 0.88, alpha: 0.08).cgColor,
          UIColor.clear.cgColor,
        ]
      : [
          UIColor(red: 0.71, green: 0.84, blue: 0.95, alpha: 0.32).cgColor,
          UIColor(red: 0.82, green: 0.91, blue: 0.97, alpha: 0.14).cgColor,
          UIColor.clear.cgColor,
        ]
    if let grad = CGGradient(colorsSpace: cs, colors: leftColors as CFArray, locations: [0, 0.5, 1]) {
      let c = CGPoint(x: w * 0.04, y: h * 0.62)
      ctx.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: w * 0.22, options: [])
    }

    // 顶边极轻冷霜薄带
    let topH = min(16, h * 0.30)
    let topColors: [CGColor] = isDark
      ? [UIColor(red: 0.83, green: 0.91, blue: 0.99, alpha: 0.18).cgColor, UIColor.clear.cgColor]
      : [UIColor(red: 0.73, green: 0.84, blue: 0.94, alpha: 0.30).cgColor, UIColor.clear.cgColor]
    if let grad = CGGradient(colorsSpace: cs, colors: topColors as CFArray, locations: [0, 1]) {
      ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: topH), options: [])
    }

    // 2. 确定性 60° 树枝状冰晶霜针（紧贴胶囊左右圆角边缘）
    var seed: UInt64 = 20260119
    func nextRand() -> CGFloat {
      seed = seed &* 6364136223846793005 &+ 1442695040888963407
      return CGFloat((seed >> 33) & 0x7fffffff) / CGFloat(0x7fffffff)
    }

    let needleColor = isDark
      ? UIColor(red: 0.92, green: 0.96, blue: 1.0, alpha: 1.0)
      : UIColor(red: 0.49, green: 0.65, blue: 0.81, alpha: 1.0)
    ctx.setLineCap(.round)

    func drawBranch(_ origin: CGPoint, angle: CGFloat, length: CGFloat, depth: Int, alpha: CGFloat, width: CGFloat) {
      if length < 2.2 || alpha < 0.025 { return }
      let end = CGPoint(x: origin.x + cos(angle) * length, y: origin.y + sin(angle) * length)
      ctx.setLineWidth(width)
      ctx.setStrokeColor(needleColor.withAlphaComponent(alpha).cgColor)
      ctx.beginPath()
      ctx.move(to: origin)
      ctx.addLine(to: end)
      ctx.strokePath()

      if depth >= 2 { return }
      let subCount = depth == 0 ? 3 : 2
      for s in 1...subCount {
        let t = CGFloat(s) / (CGFloat(subCount) + 0.55)
        let pivot = CGPoint(x: origin.x + (end.x - origin.x) * t, y: origin.y + (end.y - origin.y) * t)
        let subLen = length * (0.46 - t * 0.14) * (0.8 + nextRand() * 0.35)
        let spread: CGFloat = 0.58
        for sign: CGFloat in [-1, 1] {
          if nextRand() < 0.22 { continue }
          drawBranch(
            pivot,
            angle: angle + sign * (spread + (nextRand() - 0.5) * 0.16),
            length: subLen,
            depth: depth + 1,
            alpha: alpha * 0.72,
            width: width * 0.72
          )
        }
      }
    }

    let rightSeeds: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
      (w - 2, h * 0.16, 2.48, min(32, h * 0.52), isDark ? 0.28 : 0.38),
      (w - 14, 1, 2.02, min(24, h * 0.40), isDark ? 0.22 : 0.30),
      (w - 30, 1, 1.72, min(18, h * 0.30), isDark ? 0.17 : 0.24),
      (w - 1, h * 0.48, 2.84, min(28, h * 0.46), isDark ? 0.22 : 0.30),
      (w - 3, h * 0.80, 3.24, min(22, h * 0.36), isDark ? 0.18 : 0.25),
    ]
    for item in rightSeeds {
      drawBranch(CGPoint(x: item.0, y: item.1), angle: item.2, length: item.3, depth: 0, alpha: item.4, width: 0.50)
    }

    let leftSeeds: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
      (2, h * 0.82, -0.58, min(28, h * 0.46), isDark ? 0.23 : 0.32),
      (16, h - 1, -1.04, min(20, h * 0.32), isDark ? 0.17 : 0.24),
      (1, h * 0.46, -0.18, min(20, h * 0.34), isDark ? 0.15 : 0.22),
      (3, h * 0.18, 0.62, min(22, h * 0.36), isDark ? 0.18 : 0.26),
    ]
    for item in leftSeeds {
      drawBranch(CGPoint(x: item.0, y: item.1), angle: item.2, length: item.3, depth: 0, alpha: item.4, width: 0.46)
    }

    // 3. 角落密集、向内淡出的微细冻霜颗粒
    let dustColor = isDark
      ? UIColor(red: 0.92, green: 0.96, blue: 1.0, alpha: 1.0)
      : UIColor(red: 0.49, green: 0.65, blue: 0.79, alpha: 1.0)
    for i in 0..<280 {
      let isRight = i < 175
      let t = nextRand()
      let dist = t * t * (isRight ? w * 0.28 : w * 0.22)
      let px = isRight ? (w - dist) : dist
      let py = nextRand() * h
      let edgeFade = max(0, 1 - t)
      let alpha = (0.06 + nextRand() * (isDark ? 0.38 : 0.38)) * edgeFade
      if alpha < 0.025 { continue }
      let r = 0.34 + nextRand() * 0.52
      ctx.setFillColor(dustColor.withAlphaComponent(alpha).cgColor)
      ctx.fillEllipse(in: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2))
    }
  }
}

/// 直接堆叠在 iOS 26 原生液态玻璃胶囊顶缘的哑光粉雪层（贴合左右圆角弧面）。
@available(iOS 26.0, *)
private final class GlassTabSnowView: UIView {
  private var heights: [CGFloat] = []
  private var pillTopLocalY: CGFloat = 18
  private var capsuleRadius: CGFloat = 30
  private var isDark = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    isOpaque = false
    backgroundColor = .clear
    contentMode = .redraw
  }

  required init?(coder: NSCoder) { return nil }

  func setDark(_ dark: Bool) {
    guard isDark != dark else { return }
    isDark = dark
    setNeedsDisplay()
  }

  func configureGeometry(pillTopLocalY: CGFloat, capsuleRadius: CGFloat) {
    let changed = abs(self.pillTopLocalY - pillTopLocalY) > 0.3
      || abs(self.capsuleRadius - capsuleRadius) > 0.3
    self.pillTopLocalY = pillTopLocalY
    self.capsuleRadius = capsuleRadius
    if changed { setNeedsDisplay() }
  }

  func updateHeights(_ next: [CGFloat]) {
    heights = next
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    guard let ctx = UIGraphicsGetCurrentContext(),
          rect.width > 12,
          rect.height > 6,
          heights.count >= 4 else { return }

    let n = heights.count
    let w = rect.width
    let r = min(capsuleRadius, w * 0.25)
    // 两侧圆角最陡处（约 0.24*R）之外不再堆雪，雪沿着圆角肩部自然贴合收落
    let startX = r * 0.24
    let endX = w - startX
    let spanW = endX - startX
    guard spanW > 8 else { return }

    let dx = spanW / CGFloat(n - 1)
    let maxAllowedH = max(5, pillTopLocalY - 0.5)

    // 计算胶囊圆角顶部弧线的真实 y 坐标（让积雪贴着圆弧肩部自然下挂）
    func pillSurfaceY(at x: CGFloat) -> CGFloat {
      if x < r {
        let off = r - x
        let drop = r - sqrt(max(0, r * r - off * off))
        return pillTopLocalY + min(drop, rect.height - pillTopLocalY - 1)
      }
      if x > w - r {
        let off = x - (w - r)
        let drop = r - sqrt(max(0, r * r - off * off))
        return pillTopLocalY + min(drop, rect.height - pillTopLocalY - 1)
      }
      return pillTopLocalY
    }

    var topPts = [CGPoint]()
    var botPts = [CGPoint]()
    topPts.reserveCapacity(n)
    botPts.reserveCapacity(n)

    let taperCols = max(4, n / 12)
    var minTopY = pillTopLocalY
    for i in 0..<n {
      let x = startX + CGFloat(i) * dx
      let baseY = pillSurfaceY(at: x)
      var h = min(heights[i], maxAllowedH)
      if i < taperCols {
        let t = CGFloat(i) / CGFloat(taperCols)
        h *= t * t * (3 - 2 * t)
      } else if i > n - 1 - taperCols {
        let t = CGFloat(n - 1 - i) / CGFloat(taperCols)
        h *= t * t * (3 - 2 * t)
      }
      let topY = max(0.5, baseY - max(0, h))
      if topY < minTopY { minTopY = topY }
      topPts.append(CGPoint(x: x, y: topY))
      // 雪堆向下自然微压进液态玻璃顶缘约 3.5pt（两端收薄），像真正搭在玻璃上而非悬空
      var drape: CGFloat = 3.5
      if i < taperCols {
        let t = CGFloat(i) / CGFloat(taperCols)
        drape *= t * t * (3 - 2 * t)
      } else if i > n - 1 - taperCols {
        let t = CGFloat(n - 1 - i) / CGFloat(taperCols)
        drape *= t * t * (3 - 2 * t)
      }
      botPts.append(CGPoint(x: x, y: min(rect.height - 2.5, baseY + drape)))
    }

    let path = UIBezierPath()
    path.move(to: botPts[0])
    path.addLine(to: topPts[0])
    for i in 0..<(n - 1) {
      let p0 = topPts[i]
      let p1 = topPts[i + 1]
      let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
      path.addQuadCurve(to: mid, controlPoint: p0)
    }
    path.addLine(to: topPts[n - 1])
    path.addLine(to: botPts[n - 1])
    for i in stride(from: n - 2, through: 0, by: -1) {
      path.addLine(to: botPts[i])
    }
    path.close()

    // 淡蓝灰接触阴影：让白雪在浅/深液态玻璃上都呈现真实的贴合立体感
    ctx.saveGState()
    let shadowColor = UIColor(
      red: 0.44,
      green: 0.58,
      blue: 0.75,
      alpha: isDark ? 0.36 : 0.30
    ).cgColor
    ctx.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3.0, color: shadowColor)
    ctx.setFillColor(
      (isDark
        ? UIColor(red: 0.85, green: 0.91, blue: 0.97, alpha: 0.90)
        : UIColor(red: 0.95, green: 0.98, blue: 1.0, alpha: 0.94)).cgColor
    )
    ctx.addPath(path.cgPath)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    path.addClip()
    let cs = CGColorSpaceCreateDeviceRGB()
    let colors: [CGColor] = isDark
      ? [
          UIColor(red: 0.93, green: 0.96, blue: 1.0, alpha: 0.97).cgColor,
          UIColor(red: 0.86, green: 0.91, blue: 0.97, alpha: 0.95).cgColor,
          UIColor(red: 0.76, green: 0.85, blue: 0.93, alpha: 0.92).cgColor,
        ]
      : [
          UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98).cgColor,
          UIColor(red: 0.92, green: 0.96, blue: 0.99, alpha: 0.96).cgColor,
          UIColor(red: 0.82, green: 0.89, blue: 0.96, alpha: 0.93).cgColor,
        ]
    if let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: [0, 0.58, 1]) {
      ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: 0, y: minTopY),
        end: CGPoint(x: 0, y: pillTopLocalY + 4.5),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
      )
    }
    ctx.restoreGState()

    if !isDark {
      let rim = UIBezierPath()
      rim.move(to: topPts[0])
      for i in 0..<(n - 1) {
        let p0 = topPts[i]
        let p1 = topPts[i + 1]
        let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        rim.addQuadCurve(to: mid, controlPoint: p0)
      }
      rim.addLine(to: topPts[n - 1])
      ctx.setStrokeColor(UIColor(red: 0.60, green: 0.72, blue: 0.84, alpha: 0.48).cgColor)
      ctx.setLineWidth(0.65)
      ctx.addPath(rim.cgPath)
      ctx.strokePath()
    }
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

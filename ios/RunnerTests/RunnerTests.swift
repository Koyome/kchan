import UIKit
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  @MainActor func testGlassTabIconsAndFullLabelsFitNarrowAndWideScreens() throws {
    guard #available(iOS 26.0, *) else { return }
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 844, height: 852))
    let controller = UIViewController()
    window.rootViewController = controller
    window.isHidden = false
    defer { window.isHidden = true }
    for width in [CGFloat(302), 393, 810] {
      for largeText in [false, true] {
        let host = GlassTabBarView(frame: CGRect(x: 0, y: 726, width: width, height: 108))
        host.overrideUserInterfaceStyle = largeText ? .dark : .light
        host.traitOverrides.preferredContentSizeCategory =
          largeText ? .accessibilityExtraExtraExtraLarge : .large
        controller.view.addSubview(host)
        defer { host.removeFromSuperview() }
        host.setSnowEnabled(true, dark: largeText)
        host.select(index: 2)
        window.layoutIfNeeded()
        host.layoutIfNeeded()

        let glass = try XCTUnwrap(host.subviews.compactMap { $0 as? UIVisualEffectView }.first)
        XCTAssertGreaterThanOrEqual(glass.frame.minY, 12)
        XCTAssertGreaterThanOrEqual(host.bounds.maxY - glass.frame.maxY, 8)
        XCTAssertGreaterThanOrEqual(glass.bounds.height, 56)

        let titles = ["推荐", "放送", "搜索", "我的"]
        let visibleLabels = visibleDescendants(glass).compactMap { $0 as? UILabel }
        var previous: CGRect?
        for title in titles {
          let label = try XCTUnwrap(visibleLabels.first { $0.text == title && !$0.bounds.isEmpty })
          let frame = label.convert(label.bounds, to: host)
          XCTAssertTrue(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame))
          XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, frame.width + 0.5)
          if let previous { XCTAssertLessThan(previous.maxX, frame.minX) }
          previous = frame
        }

        var selections: [Int] = []
        host.onSelect = { selections.append($0) }
        host.select(index: 1)
        host.select(index: 99)
        XCTAssertTrue(selections.isEmpty, "Programmatic updates must not echo to Flutter")
        let lastTab = try XCTUnwrap(
          visibleDescendants(glass).compactMap { $0 as? UIControl }
            .first { $0.accessibilityIdentifier == "kchan-tab-3" }
        )
        lastTab.sendActions(for: .touchUpInside)
        XCTAssertEqual(selections, [3])
      }
    }
  }

  @MainActor private func visibleDescendants(_ view: UIView) -> [UIView] {
    view.subviews.filter { !$0.isHidden && $0.alpha > 0.01 }
      .flatMap { [$0] + visibleDescendants($0) }
  }
}

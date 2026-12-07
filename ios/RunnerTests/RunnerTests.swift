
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
        host.select(index: 2)
        window.layoutIfNeeded()
        host.layoutIfNeeded()
        let bar = try XCTUnwrap(host.subviews.compactMap { $0 as? UITabBar }.first)
        bar.layoutIfNeeded()

        let titles = ["推荐", "放送", "搜索", "我的"]
        let items = try XCTUnwrap(bar.items)
        XCTAssertEqual(items.compactMap(\.title), titles)
        XCTAssertTrue(items.allSatisfy { $0.image != nil && $0.selectedImage != nil })
        XCTAssertEqual(bar.selectedItem?.tag, 2)
        XCTAssertEqual(bar.bounds.width, width, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(bar.frame.minY, 8)
        XCTAssertGreaterThanOrEqual(host.bounds.maxY - bar.frame.maxY, 8)
        XCTAssertGreaterThanOrEqual(bar.bounds.height, 44)

        let visibleLabels = visibleDescendants(bar).compactMap { $0 as? UILabel }
        var previous: CGRect?
        for title in titles {
          let label = try XCTUnwrap(visibleLabels.first { $0.text == title && !$0.bounds.isEmpty })
          let frame = label.convert(label.bounds, to: host)
          XCTAssertTrue(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame))
          XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, frame.width + 0.5)
          XCTAssertLessThanOrEqual(label.intrinsicContentSize.height, frame.height + 0.5)
          if let previous { XCTAssertLessThan(previous.maxX, frame.minX) }
          previous = frame
        }

        var selections: [Int] = []
        host.onSelect = { selections.append($0) }
        host.select(index: 1)
        host.select(index: 99)
        XCTAssertEqual(bar.selectedItem?.tag, 1)
        XCTAssertTrue(selections.isEmpty, "Programmatic updates must not echo to Flutter")
        bar.delegate?.tabBar?(bar, didSelect: items[3])
        XCTAssertEqual(selections, [3])
      }
    }
  }

  @MainActor private func visibleDescendants(_ view: UIView) -> [UIView] {
    view.subviews.filter { !$0.isHidden && $0.alpha > 0.01 }
      .flatMap { [$0] + visibleDescendants($0) }
  }
}

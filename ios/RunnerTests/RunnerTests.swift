
import UIKit
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  @MainActor func testGlassTabIconsAndFullLabelsFitNarrowAndWideScreens() {
    guard #available(iOS 26.0, *) else { return }
    for width in [CGFloat(302), 375, 810] {
      for textSize in [13.0, 24.0] {
        let bar = GlassTabBarView(frame: CGRect(x: 0, y: 0, width: width,
                                                height: 72.0 + textSize - 13.0))
        let window = UIWindow(frame: bar.bounds)
        window.rootViewController = UIViewController()
        window.rootViewController!.view.addSubview(bar)
        window.isHidden = false
        bar.update(index: 2, textSize: textSize, animated: false)
        window.layoutIfNeeded()
        bar.layoutIfNeeded()

        let buttons = descendants(bar).compactMap { $0 as? UIButton }
          .filter { $0.accessibilityIdentifier?.hasPrefix("kchan-tab-") == true }
          .sorted { $0.tag < $1.tag }
        XCTAssertEqual(buttons.count, 4)
        XCTAssertEqual(buttons.map(\.accessibilityLabel), ["推荐", "放送", "搜索", "我的"])
        XCTAssertEqual(Set(buttons.map { Int($0.frame.width.rounded()) }).count, 1)
        let expectedWidth = (width - 10) / 4
        for button in buttons {
          button.layoutIfNeeded()
          XCTAssertEqual(button.bounds.width, expectedWidth, accuracy: 0.5)
          XCTAssertGreaterThanOrEqual(button.bounds.height, 44)
          guard let label = descendants(button).compactMap({ $0 as? UILabel }).first,
                let icon = descendants(button).compactMap({ $0 as? UIImageView }).first else {
            XCTFail("A tab is missing its icon or title")
            continue
          }
          let labelFrame = label.convert(label.bounds, to: button)
          let iconFrame = icon.convert(icon.bounds, to: button)
          XCTAssertTrue(button.bounds.contains(labelFrame))
          XCTAssertTrue(button.bounds.contains(iconFrame))
          XCTAssertLessThanOrEqual(iconFrame.maxY, labelFrame.minY)
          XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, labelFrame.width)
          // Coordinate conversion can introduce subpixel rounding.
          XCTAssertLessThanOrEqual(label.intrinsicContentSize.height, labelFrame.height + 0.01)
          XCTAssertEqual(button.accessibilityTraits.contains(.selected), button.tag == 2)
        }

        var selected: Int?
        bar.onSelect = { selected = $0 }
        buttons.last?.sendActions(for: .touchUpInside)
        XCTAssertEqual(selected, 3)
        XCTAssertTrue(buttons.last?.accessibilityTraits.contains(.selected) == true)
        window.isHidden = true
      }
    }
  }

  @MainActor private func descendants(_ view: UIView) -> [UIView] {
    view.subviews.flatMap { [$0] + descendants($0) }
  }
}

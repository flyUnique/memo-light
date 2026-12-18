#if targetEnvironment(simulator)
import SwiftUI
import XCTest
@testable import Memolight

final class ScrollFeedbackTests: XCTestCase {
    @MainActor
    func testBackupPageKeepsVerticalFeedbackWhenContentFits() async throws {
        // A parent may only bounce overflowing content. The page owns its vertical feedback.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let controller = UIHostingController(rootView: BackupView()
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .frame(width: 700, height: 1600))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()

        func pageScroll(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, !scroll.isPagingEnabled,
               scroll.bounds.height > 1000, scroll.contentSize.height > 100 {
                return scroll
            }
            for child in view.subviews {
                if let scroll = pageScroll(in: child) { return scroll }
            }
            return nil
        }
        for _ in 0..<30 where pageScroll(in: controller.view) == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let page = try XCTUnwrap(pageScroll(in: controller.view))
        XCTAssertLessThan(page.contentSize.height, page.bounds.height)
        XCTAssertTrue(page.isScrollEnabled && page.bounces)
        XCTAssertTrue(page.alwaysBounceVertical)
    }
}
#endif

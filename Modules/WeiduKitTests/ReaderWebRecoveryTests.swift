import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import WeiduKit

final class ReaderWebRecoveryTests: XCTestCase {
    @MainActor
    func testTerminatedBackgroundReaderRedrawsCachedArticleAndRestoresScroll() async throws {
        let paragraphs = String(repeating: "<p>A line of article content.</p>", count: 200)
        let article = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
        <body><h1>Cached article</h1>\(paragraphs)</body></html>
        """
        var loading = true
        var failure: String?
        func reader(_ phase: ScenePhase) -> ReaderWebView {
            ReaderWebView(html: article, contentID: "cached", baseURL: nil, scenePhase: phase,
                nextPage: nil, previousPage: nil, turnRequest: nil, onTurn: { _, _ in false },
                onReaderAction: { _ in }, onOpenExternal: { _ in }, onBackDrag: { _ in },
                onBackEnd: { _, _, _ in }, onOriginalDrag: { _ in }, onOriginalEnd: { _, _, _ in },
                onPullActive: { _ in }, onProgress: { _ in }, onShowHeader: { _ in }, retryRequest: nil,
                onContentLoading: { _, active, error in loading = active; failure = error })
        }
        let coordinator = reader(.active).makeCoordinator()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            coordinator.invalidate()
            window.isHidden = true
            previousWindow?.makeKey()
        }
        let container = controller.view!
        coordinator.install(in: container)
        let original = try XCTUnwrap(container.subviews.compactMap { $0 as? WKWebView }.first)
        try await waitFor { !loading && original.bounds.height > 0 && original.scrollView.contentSize.height > original.bounds.height }
        XCTAssertNil(failure)
        let scroll = original.scrollView
        let originalRange = scroll.contentSize.height - scroll.bounds.height
        let target = originalRange * 0.45
        scroll.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        XCTAssertEqual(scroll.contentOffset.y, target, accuracy: 1, "The original article must be scrolled before backgrounding")
        let originalProgress = scroll.contentOffset.y / originalRange

        coordinator.update(reader(.inactive))
        coordinator.update(reader(.background))
        coordinator.webViewWebContentProcessDidTerminate(original)
        XCTAssertTrue(original.superview === container, "Recovery waits until the reader is active again")
        coordinator.update(reader(.active))
        let restored = try XCTUnwrap(container.subviews.compactMap { $0 as? WKWebView }.first)
        XCTAssertFalse(restored === original)
        let restoredScroll = restored.scrollView
        try await waitFor { !loading && restored.alpha == 1 && restoredScroll.contentSize.height > restoredScroll.bounds.height }
        XCTAssertNil(failure)
        XCTAssertTrue(restored.isUserInteractionEnabled)
        // WebKit can use a different scrollable height when it lays out the recreated view.
        let restoredRange = restoredScroll.contentSize.height - restoredScroll.bounds.height
        let progress = restoredScroll.contentOffset.y / restoredRange
        XCTAssertEqual(progress, originalProgress, accuracy: 0.01)
        let title: String? = try await withCheckedThrowingContinuation { continuation in
            restored.evaluateJavaScript("document.querySelector('h1').textContent") { value, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: value as? String) }
            }
        }
        XCTAssertEqual(title, "Cached article")
        coordinator.webViewWebContentProcessDidTerminate(original)
        XCTAssertTrue(restored.superview === container, "An old web view cannot disrupt the recovered reader")
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Reader WebKit recovery did not settle.")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

import SwiftUI
import XCTest
@testable import AgentVista

final class AgentVistaScrollViewTests: XCTestCase {
    private let content = CGSize(width: 400, height: 600)

    func testIndicatorTracksScrollingToEndAndBackUp() {
        func visible(at offset: CGFloat) -> Bool {
            ScrollHint.hasMore(content: content, viewport: CGRect(x: 0, y: offset, width: 200, height: 250), axis: .vertical)
        }
        XCTAssertTrue(visible(at: 0))
        XCTAssertTrue(visible(at: 349))
        XCTAssertFalse(visible(at: 349.9))
        XCTAssertFalse(visible(at: 350))
        XCTAssertFalse(visible(at: 362))
        XCTAssertTrue(visible(at: 300))
    }

    func testFittingContentAndLeadingBounceDoNotShowAnIndicator() {
        XCTAssertFalse(ScrollHint.hasMore(content: content, viewport: .zero, axis: .vertical))
        for height: CGFloat in [600, 750] {
            let viewport = CGRect(x: 0, y: -12, width: 100, height: height)
            XCTAssertFalse(ScrollHint.hasMore(content: content, viewport: viewport, axis: .vertical))
        }
    }

    func testResizingAndHorizontalOverflowAreIndependent() {
        var viewport = CGRect(x: 0, y: 0, width: 300, height: 600)
        XCTAssertTrue(ScrollHint.hasMore(content: content, viewport: viewport, axis: .horizontal))
        XCTAssertFalse(ScrollHint.hasMore(content: content, viewport: viewport, axis: .vertical))
        viewport.origin.x = 100
        viewport.size.height = 480
        XCTAssertFalse(ScrollHint.hasMore(content: content, viewport: viewport, axis: .horizontal))
        XCTAssertTrue(ScrollHint.hasMore(content: content, viewport: viewport, axis: .vertical))
    }
}

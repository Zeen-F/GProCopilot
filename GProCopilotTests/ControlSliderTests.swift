import XCTest
@testable import GProCopilot

final class ControlSliderTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testValueBecomingNilCancelsDragAndResetsEveryStateField() {
        var state = ControlSliderDragState()
        state.begin()
        XCTAssertNil(state.recordChange(target: 55, now: start, throttleInterval: 0,
                                        hasLiveChange: true))
        XCTAssertEqual(state.recordChange(target: 60, now: start, throttleInterval: 0,
                                          hasLiveChange: true), 60)
        XCTAssertTrue(state.didLiveWrite)
        XCTAssertEqual(state.lastLiveSent, 60)

        XCTAssertTrue(state.cancel())
        XCTAssertFalse(state.isDragging)
        XCTAssertEqual(state.dragChangeCount, 0)
        XCTAssertFalse(state.didLiveWrite)
        XCTAssertNil(state.lastLiveSent)
        XCTAssertEqual(state.lastLiveWriteAt, .distantPast)
        XCTAssertFalse(state.cancel(), "重复取消不应重复触发结束回调")
    }

    func testDisablingSliderCancelsDragWithoutCommitting() {
        var state = ControlSliderDragState()
        state.begin()
        _ = state.recordChange(target: 60, now: start, throttleInterval: 0, hasLiveChange: true)
        _ = state.recordChange(target: 70, now: start, throttleInterval: 0, hasLiveChange: true)

        XCTAssertTrue(state.cancel())
        XCTAssertFalse(state.isDragging)
        XCTAssertFalse(state.didLiveWrite)
        XCTAssertNil(state.lastLiveSent)
    }

    func testDisappearCommitsChangedValueOnceAndResetsState() {
        var state = ControlSliderDragState()
        state.begin()
        _ = state.recordChange(target: 55, now: start, throttleInterval: 0, hasLiveChange: true)
        _ = state.recordChange(target: 60, now: start, throttleInterval: 0, hasLiveChange: true)

        let outcome = state.finish(target: 70, externalValue: 50, commitOnFinish: true)
        XCTAssertEqual(outcome, .commit(70, isDiscrete: false))
        XCTAssertFalse(state.isDragging)
        XCTAssertEqual(state.dragChangeCount, 0)
        XCTAssertFalse(state.didLiveWrite)
        XCTAssertNil(state.lastLiveSent)
        XCTAssertEqual(state.finish(target: 70, externalValue: 50, commitOnFinish: true), .none)
    }

    func testDisappearWithoutLiveWriteStillCommitsChangedValueAsDiscrete() {
        var state = ControlSliderDragState()
        state.begin()
        _ = state.recordChange(target: 70, now: start, throttleInterval: 0, hasLiveChange: false)

        let outcome = state.finish(target: 70, externalValue: 50, commitOnFinish: true)
        XCTAssertEqual(outcome, .commit(70, isDiscrete: true))
        XCTAssertFalse(state.isDragging)
    }

    func testDisappearWithUnchangedValueRollsBackWithoutCommit() {
        var state = ControlSliderDragState()
        state.begin()

        let outcome = state.finish(target: 50, externalValue: 50, commitOnFinish: true)
        XCTAssertEqual(outcome, .none)
        XCTAssertFalse(state.isDragging)
    }

    func testNormalReleaseAlwaysCommitsEvenWithSameValue() {
        var state = ControlSliderDragState()
        state.begin()
        let outcome = state.finish(target: 50, externalValue: 50, commitOnFinish: true,
                                   forceCommit: true)
        XCTAssertEqual(outcome, .commit(50, isDiscrete: true))
    }
}

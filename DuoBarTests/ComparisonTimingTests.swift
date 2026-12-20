import XCTest
@testable import DuoBar

final class ComparisonTimingTests: XCTestCase {
    func testCompletedComparisonReportsConsecutiveDurations() throws {
        var tracker = ComparisonTimingTracker(startedAt: 10)
        tracker.recordFrame(receivedAt: 10.25, decision: .empty, event: nil)
        tracker.recordFrame(receivedAt: 10.5, decision: .reaction, event: .init(milestone: .faceReady, at: 10.75))
        tracker.recordFrame(receivedAt: 11, decision: .reactionComplete, event: .init(milestone: .reactionConfirmed, at: 11.25))
        tracker.recordFrame(receivedAt: 11.5, decision: .quality, event: nil)

        let report = try XCTUnwrap(tracker.finish(.completed, at: 11.75))
        XCTAssertEqual(report, ComparisonTimingReport(
            totalMS: 1_750, firstFrameMS: 250, faceSearchMS: 500, reactionMS: 500, comparisonMS: 500,
            outcome: .completed, lastRejection: nil, interruptedStage: nil
        ))
    }

    func testInterruptionBeforeFirstFrameReportsTheCameraWait() throws {
        let tracker = ComparisonTimingTracker(startedAt: 10)

        let report = try XCTUnwrap(tracker.finish(.firstFrameTimeout, at: 12))
        XCTAssertEqual(report, ComparisonTimingReport(
            totalMS: 2_000, firstFrameMS: 2_000, faceSearchMS: nil, reactionMS: nil, comparisonMS: nil,
            outcome: .firstFrameTimeout, lastRejection: nil, interruptedStage: .camera
        ))
    }

    func testInterruptionWhileSearchingKeepsLastRejectionAcrossNeutralFrames() throws {
        var tracker = ComparisonTimingTracker(startedAt: 10)
        tracker.recordFrame(receivedAt: 10.25, decision: .empty, event: nil)
        tracker.recordFrame(receivedAt: 10.5, decision: .outside, event: nil)
        tracker.recordFrame(receivedAt: 10.75, decision: .spacing, event: nil)

        let report = try XCTUnwrap(tracker.finish(.timeout, at: 11.5))
        XCTAssertEqual(report, ComparisonTimingReport(
            totalMS: 1_500, firstFrameMS: 250, faceSearchMS: 1_250, reactionMS: nil, comparisonMS: nil,
            outcome: .timeout, lastRejection: .outside, interruptedStage: .face
        ))
    }

    func testEnteringAStageClearsThePreviousRejection() throws {
        var tracker = ComparisonTimingTracker(startedAt: 10)
        tracker.recordFrame(receivedAt: 10.25, decision: .empty, event: nil)
        tracker.recordFrame(receivedAt: 10.5, decision: .reaction, event: .init(milestone: .faceReady, at: 10.5))

        let reaction = try XCTUnwrap(tracker.finish(.reactionMissing, at: 11))
        XCTAssertEqual(reaction, ComparisonTimingReport(
            totalMS: 1_000, firstFrameMS: 250, faceSearchMS: 250, reactionMS: 500, comparisonMS: nil,
            outcome: .reactionMissing, lastRejection: nil, interruptedStage: .reaction
        ))

        tracker.recordFrame(receivedAt: 10.75, decision: .eyesUnclear, event: nil)
        tracker.recordFrame(receivedAt: 11, decision: .reactionComplete, event: .init(milestone: .reactionConfirmed, at: 11))
        let comparison = try XCTUnwrap(tracker.finish(.cancelled, at: 11.5))
        XCTAssertEqual(comparison, ComparisonTimingReport(
            totalMS: 1_500, firstFrameMS: 250, faceSearchMS: 250, reactionMS: 500, comparisonMS: 500,
            outcome: .cancelled, lastRejection: nil, interruptedStage: .comparison
        ))

        tracker.recordFrame(receivedAt: 11.25, decision: .analysis, event: nil)
        XCTAssertEqual(tracker.finish(.processingError, at: 11.5)?.lastRejection, .analysis)
    }

    func testCompletedOutcomeWithoutFullTelemetryKeepsUnknownDurationsNil() throws {
        var tracker = ComparisonTimingTracker(startedAt: 10)
        let noFrames = try XCTUnwrap(tracker.finish(.completed, at: 11))
        XCTAssertEqual(noFrames, ComparisonTimingReport(
            totalMS: 1_000, firstFrameMS: nil, faceSearchMS: nil, reactionMS: nil, comparisonMS: nil,
            outcome: .completed, lastRejection: nil, interruptedStage: nil
        ))

        tracker.recordFrame(receivedAt: 10.25, decision: .reaction, event: .init(milestone: .faceReady, at: 10.25))
        tracker.recordFrame(receivedAt: 10.5, decision: .eyesUnclear, event: nil)
        let partial = try XCTUnwrap(tracker.finish(.completed, at: 11))
        XCTAssertEqual(partial, ComparisonTimingReport(
            totalMS: 1_000, firstFrameMS: 250, faceSearchMS: 0, reactionMS: nil, comparisonMS: nil,
            outcome: .completed, lastRejection: nil, interruptedStage: nil
        ))
    }

    func testInvalidMilestonesPreserveValidFrameObservationsAndTransitions() throws {
        var tracker = ComparisonTimingTracker(startedAt: 10)
        tracker.recordFrame(receivedAt: 10.25, decision: .empty, event: .init(milestone: .reactionConfirmed, at: 10.25))
        tracker.recordFrame(receivedAt: 10.5, decision: .outside, event: .init(milestone: .faceReady, at: 10.25))
        tracker.recordFrame(receivedAt: 10.75, decision: .reaction, event: .init(milestone: .faceReady, at: .nan))
        XCTAssertEqual(tracker.finish(.timeout, at: 11)?.interruptedStage, .face)
        XCTAssertEqual(tracker.finish(.timeout, at: 11)?.lastRejection, .outside)

        tracker.recordFrame(receivedAt: 11, decision: .reaction, event: .init(milestone: .faceReady, at: 11))
        tracker.recordFrame(receivedAt: 11.25, decision: .eyesUnclear, event: .init(milestone: .faceReady, at: 11.25))
        tracker.recordFrame(receivedAt: 11.5, decision: .reactionComplete, event: .init(milestone: .reactionConfirmed, at: 11.5))
        tracker.recordFrame(receivedAt: 11.75, decision: .reactionComplete, event: .init(milestone: .reactionConfirmed, at: 11.75))
        let report = try XCTUnwrap(tracker.finish(.completed, at: 12))
        XCTAssertEqual(report, ComparisonTimingReport(
            totalMS: 2_000, firstFrameMS: 250, faceSearchMS: 750, reactionMS: 500, comparisonMS: 500,
            outcome: .completed, lastRejection: nil, interruptedStage: nil
        ))
    }

    func testFrameAndFinishTimestampsMustBeMonotonicAndFinite() throws {
        var tracker = ComparisonTimingTracker(startedAt: 10)
        tracker.recordFrame(receivedAt: .nan, decision: .outside, event: nil)
        tracker.recordFrame(receivedAt: -.infinity, decision: .outside, event: nil)
        tracker.recordFrame(receivedAt: 9, decision: .outside, event: nil)
        tracker.recordFrame(receivedAt: Double.greatestFiniteMagnitude, decision: .outside, event: nil)
        tracker.recordFrame(receivedAt: 10.25, decision: .empty, event: nil)
        tracker.recordFrame(receivedAt: 10.25, decision: .outside, event: .init(milestone: .faceReady, at: 10.25))
        XCTAssertEqual(tracker.finish(.timeout, at: 10.25)?.lastRejection, .empty)

        tracker.recordFrame(receivedAt: 10.5, decision: .reaction, event: .init(milestone: .faceReady, at: 10.75))
        tracker.recordFrame(receivedAt: 10.625, decision: .outside, event: nil)
        tracker.recordFrame(receivedAt: 10.125, decision: .outside, event: nil)
        XCTAssertNil(tracker.finish(.cancelled, at: 10.5))
        XCTAssertNil(tracker.finish(.cancelled, at: .infinity))
        XCTAssertNil(tracker.finish(.cancelled, at: .nan))
        XCTAssertNil(ComparisonTimingTracker(startedAt: .nan).finish(.cancelled, at: 11))

        tracker.recordFrame(receivedAt: 10.875, decision: .reactionHint, event: nil)
        XCTAssertNil(tracker.finish(.cancelled, at: 10.75))
        let report = try XCTUnwrap(tracker.finish(.cancelled, at: 11))
        XCTAssertEqual(report, ComparisonTimingReport(
            totalMS: 1_000, firstFrameMS: 250, faceSearchMS: 500, reactionMS: 250, comparisonMS: nil,
            outcome: .cancelled, lastRejection: nil, interruptedStage: .reaction
        ))
    }
}

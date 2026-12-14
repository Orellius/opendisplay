// SPDX-License-Identifier: AGPL-3.0-only
// Copyright © 2026 Orellius - https://github.com/Orellius/opendisplay

import Foundation
import XCTest
@testable import OpenDisplay

final class ScaledResolutionTests: XCTestCase {
    func testAutoRevertExecutesEvenWhenMainRunLoopIsNotServiced() {
        // Reproduces the non-GUI / App Nap defect: when the main queue is blocked or
        // suspended, the auto-revert timer must still execute teardown on its background
        // queue instead of stalling behind DispatchQueue.main.async.
        let scaled = ScaledResolution()
        let reverted = DispatchSemaphore(value: 0)
        scaled.onTeardown = {
            reverted.signal()
        }

        scaled.arm(after: 0.1)

        // Blocking the main thread simulates App Nap / non-GUI runloop starvation.
        let result = reverted.wait(timeout: .now() + 0.6)
        XCTAssertEqual(result, .success, "Auto-revert must fire even when main queue is stalled")
        XCTAssertFalse(scaled.awaitingConfirm)
    }

    func testConfirmCancelsAutoRevert() {
        let scaled = ScaledResolution()
        let reverted = DispatchSemaphore(value: 0)
        scaled.onTeardown = {
            reverted.signal()
        }

        scaled.arm(after: 0.15)
        XCTAssertTrue(scaled.awaitingConfirm)
        scaled.confirm()
        XCTAssertFalse(scaled.awaitingConfirm)

        let result = reverted.wait(timeout: .now() + 0.35)
        XCTAssertEqual(result, .timedOut, "Confirm must cancel the pending auto-revert")
    }

    func testOptionsGenerateEvenHiDPISizesWithinLimits() {
        let options = ScaledResolution.options(nativeW: 2560, nativeH: 1440)
        XCTAssertFalse(options.isEmpty)

        // Sorted largest looksW first.
        let widths = options.map(\.looksW)
        XCTAssertEqual(widths, widths.sorted(by: >))

        // Every option must have even dimensions and fit inside the 8K virtual framebuffer.
        for opt in options {
            XCTAssertEqual(opt.looksW % 2, 0)
            XCTAssertEqual(opt.looksH % 2, 0)
            XCTAssertLessThanOrEqual(opt.pxW, 7680)
            XCTAssertLessThanOrEqual(opt.pxH, 4320)
            XCTAssertGreaterThanOrEqual(opt.looksW, 640)
            XCTAssertGreaterThanOrEqual(opt.looksH, 360)
        }
    }

    func testOptionsReturnEmptyForInvalidDimensions() {
        XCTAssertTrue(ScaledResolution.options(nativeW: 0, nativeH: 1440).isEmpty)
        XCTAssertTrue(ScaledResolution.options(nativeW: 2560, nativeH: 0).isEmpty)
        XCTAssertTrue(ScaledResolution.options(nativeW: -1, nativeH: -1).isEmpty)
    }

    func testManualRevertCancelsTimerAndIsIdempotent() {
        let scaled = ScaledResolution()
        var teardownCount = 0
        let lock = NSLock()
        scaled.onTeardown = {
            lock.lock()
            teardownCount += 1
            lock.unlock()
        }

        scaled.arm(after: 0.1)
        scaled.revert()
        scaled.revert()
        XCTAssertFalse(scaled.awaitingConfirm)

        Thread.sleep(forTimeInterval: 0.25)
        lock.lock()
        let finalCount = teardownCount
        lock.unlock()
        XCTAssertEqual(finalCount, 1, "Idempotent revert should tear down exactly once and cancel pending timer")
    }

    func testAutoRevertNotifiesMainQueueCallback() {
        let scaled = ScaledResolution()
        let uiNotified = expectation(description: "onAutoRevert called on main queue")
        scaled.onAutoRevert = {
            XCTAssertTrue(Thread.isMainThread)
            uiNotified.fulfill()
        }

        scaled.arm(after: 0.08)
        wait(for: [uiNotified], timeout: 1.0)
        XCTAssertFalse(scaled.awaitingConfirm)
    }
}

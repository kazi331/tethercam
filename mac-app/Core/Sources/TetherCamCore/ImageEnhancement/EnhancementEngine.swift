// SPDX-License-Identifier: MIT
// EnhancementEngine.swift
// TetherCam for macOS: the gate in front of the renderer. At most one frame is
// in flight and there is no queue: a frame that arrives while the GPU is busy is
// dropped, so latency cannot accumulate.

import CoreVideo
import Foundation

public struct EnhancementStats: Equatable, Sendable {
    /// GPU-processed frames per second, over the last one-second window.
    public var processingFPS: Double = 0
    /// Submit to finished frame (encode, GPU queue and execution), same window.
    public var averageMilliseconds: Double = 0
    /// Frames dropped because the GPU or every output buffer was busy.
    public var droppedFrames: UInt64 = 0
    /// Frames skipped on purpose by the frame rate limit.
    public var rateLimitedFrames: UInt64 = 0
    /// Frames published unprocessed because processing failed.
    public var failedFrames: UInt64 = 0
    /// "1920x1080", "-" before the first frame.
    public var resolution = "-"

    public init() {}
}

public final class EnhancementEngine: @unchecked Sendable {

    private let renderer: MetalRenderer

    private let lock = NSLock()
    private var current: EnhancementSettings
    private var busy = false
    private var needsNewBuffers = false
    private var pacer = FramePacer()
    private var stats = EnhancementStats()
    private var windowStart = DispatchTime.now().uptimeNanoseconds
    private var windowFrames = 0
    private var windowNanos: UInt64 = 0
    private var lastCompleted: UInt64 = 0

    /// Separate from `lock`: held while a finished frame is delivered, so that
    /// `invalidate()` returning guarantees no late frame follows.
    private let deliveryLock = NSLock()
    private var active = true

    /// Compiles the shader (tens to hundreds of ms): call off the main thread.
    public init(settings: EnhancementSettings) throws {
        current = settings
        renderer = try MetalRenderer()
    }

    public var settings: EnhancementSettings {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// Starts a fresh output pool with the next frame. Called per sink session:
    /// samples left in a closed queue must not count against the new one.
    public func resetBuffers() {
        lock.withLock { needsNewBuffers = true }
    }

    /// Discards any frame still in flight.
    public func invalidate() {
        deliveryLock.withLock { active = false }
    }

    public func snapshot() -> EnhancementStats {
        lock.withLock {
            var s = stats
            // Nothing completed recently: do not show a stale rate.
            if DispatchTime.now().uptimeNanoseconds - lastCompleted > 2_000_000_000 {
                s.processingFPS = 0
                s.averageMilliseconds = 0
            }
            return s
        }
    }

    /// Never blocks on the GPU. `deliver` is called at most once: immediately
    /// (bypass or failure), later from a Metal thread, or not at all (dropped).
    public func process(_ frame: CVPixelBuffer, capturePtsUs: Int64,
                        deliver: @escaping (CVPixelBuffer) -> Void) {
        let started = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        let settings = current
        if !pacer.accept(ptsUs: capturePtsUs, target: settings.targetFrameRate) {
            stats.rateLimitedFrames += 1
            lock.unlock()
            return
        }
        if busy {
            stats.droppedFrames += 1
            lock.unlock()
            return
        }
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)
        let size = settings.resolution.size(forSource: width, height)
        stats.resolution = "\(size.width)x\(size.height)"
        // Nothing to change: do not touch the GPU.
        if settings.adjustments == .neutral && size == (width, height) {
            lock.unlock()
            deliver(frame)
            return
        }
        busy = true
        let newBuffers = needsNewBuffers
        needsNewBuffers = false
        lock.unlock()
        // Safe here: `busy` gives this call exclusive use of the renderer.
        if newBuffers { renderer.discardPool() }

        let result = renderer.submit(frame, adjustments: settings.adjustments, processing: size) { output in
            self.deliveryLock.withLock {
                if self.active { deliver(output ?? frame) }
            }
            self.finish(started: started, failed: output == nil)
        }

        switch result {
        case .submitted:
            break
        case .poolExhausted:
            lock.withLock { busy = false; stats.droppedFrames += 1 }
        case .failed:
            deliver(frame)
            lock.withLock { busy = false; stats.failedFrames += 1 }
        }
    }

    private func finish(started: UInt64, failed: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        defer { lock.unlock() }
        busy = false
        if failed { stats.failedFrames += 1; return }
        // Restart the window after a pause so the rate is not diluted.
        if now - lastCompleted > 2_000_000_000 {
            windowStart = started
            windowFrames = 0
            windowNanos = 0
        }
        lastCompleted = now
        windowFrames += 1
        windowNanos += now - started
        let elapsed = now - windowStart
        if elapsed >= 1_000_000_000 || stats.processingFPS == 0 {
            stats.averageMilliseconds = Double(windowNanos) / Double(windowFrames) / 1e6
            if elapsed >= 1_000_000_000 {
                stats.processingFPS = Double(windowFrames) * 1e9 / Double(elapsed)
                windowStart = now
                windowFrames = 0
                windowNanos = 0
            }
        }
    }
}

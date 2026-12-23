// SPDX-License-Identifier: MIT
// FramePacer.swift
// TetherCam for macOS: caps the frame rate by dropping frames, never by
// waiting. Driven by the phone's capture timestamps, so network jitter on
// arrival cannot cause false drops.

struct FramePacer {
    private var nextDueUs: Int64?

    mutating func accept(ptsUs: Int64, target: TargetFrameRate) -> Bool {
        guard target != .matchSource else { nextDueUs = nil; return true }
        let interval = Int64(1_000_000 / target.rawValue)
        // First frame, or the timeline jumped (reconnect, pause): restart.
        guard let due = nextDueUs, abs(ptsUs - due) <= 2 * interval else {
            nextDueUs = ptsUs + interval
            return true
        }
        if ptsUs < due - interval / 4 { return false }
        nextDueUs = abs(ptsUs - due) > interval ? ptsUs + interval : due + interval
        return true
    }
}

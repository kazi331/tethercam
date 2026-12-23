// SPDX-License-Identifier: MIT
// EnhancementSettings.swift
// TetherCam for macOS: the user-facing model of the optional image enhancement,
// its presets, and the two small pure decisions (processing size, frame pacing).

import Foundation

public enum NoiseReductionLevel: Int, Codable, CaseIterable, Sendable {
    case off = 0, fast, balanced, quality
}

public enum TargetFrameRate: Int, Codable, CaseIterable, Sendable {
    case matchSource = 0
    case fps30 = 30
    case fps60 = 60
}

public enum ProcessingResolution: Int, Codable, CaseIterable, Sendable {
    case matchSource = 0
    case p1080 = 1080
    case p720 = 720

    /// Size the filter pass runs at. Never upscales, keeps the aspect ratio and
    /// returns even dimensions (NV12 chroma is subsampled 2x2).
    public func size(forSource width: Int, _ height: Int) -> (width: Int, height: Int) {
        guard self != .matchSource, height > rawValue else { return (width, height) }
        let w = Int((Double(width) * Double(rawValue) / Double(height)).rounded())
        return (w & ~1, rawValue & ~1)
    }
}

public enum EnhancementPreset: String, Codable, CaseIterable, Sendable {
    case natural, lowLight, studio, cool, custom
}

public struct ImageAdjustments: Codable, Equatable, Sendable {
    public var noiseReduction: NoiseReductionLevel = .off
    public var temperature = 0.0   // -1 cool ... +1 warm
    public var tint = 0.0          // -1 green ... +1 magenta
    public var exposure = 0.0      // EV, -2 ... +2
    public var shadows = 0.0       // -1 ... +1
    public var highlights = 0.0    // -1 ... +1
    public var contrast = 1.0      // 0.5 ... 1.5
    public var saturation = 1.0    // 0 ... 2
    public var sharpness = 0.0     // 0 ... 1

    public init() {}

    /// Changes nothing: the engine skips the GPU for this.
    public static let neutral = ImageAdjustments()

    public static let natural: ImageAdjustments = {
        var a = ImageAdjustments()
        a.noiseReduction = .fast
        a.highlights = -0.05
        a.contrast = 1.03
        a.saturation = 1.04
        a.sharpness = 0.2
        return a
    }()

    public static let lowLight: ImageAdjustments = {
        var a = ImageAdjustments()
        a.noiseReduction = .balanced
        a.exposure = 0.35
        a.shadows = 0.35
        a.highlights = -0.15
        a.saturation = 1.05
        a.sharpness = 0.1
        return a
    }()

    public static let studio: ImageAdjustments = {
        var a = ImageAdjustments()
        a.noiseReduction = .fast
        a.shadows = 0.05
        a.highlights = -0.15
        a.contrast = 1.08
        a.saturation = 1.06
        a.sharpness = 0.3
        return a
    }()
}

extension ImageAdjustments {
    public static let cool: ImageAdjustments = {
        var a = ImageAdjustments()
        a.temperature = -1.0
        a.tint = 0.02
        a.exposure = 0.06
        a.shadows = 0.31
        a.highlights = 0.21
        a.contrast = 1.06
        a.saturation = 1.08
        a.sharpness = 0.52
        return a
    }()
}

public struct EnhancementSettings: Codable, Equatable, Sendable {
    public var isEnabled = false
    public private(set) var preset: EnhancementPreset = .natural
    public private(set) var adjustments: ImageAdjustments = .natural
    /// The user's own values, kept while a built-in preset is selected.
    public private(set) var customAdjustments: ImageAdjustments = .natural
    public var targetFrameRate: TargetFrameRate = .matchSource
    public var resolution: ProcessingResolution = .matchSource

    public init() {}

    public mutating func select(_ newPreset: EnhancementPreset) {
        preset = newPreset
        switch newPreset {
        case .natural: adjustments = .natural
        case .lowLight: adjustments = .lowLight
        case .studio: adjustments = .studio
        case .cool: adjustments = .cool
        case .custom: adjustments = customAdjustments
        }
    }

    /// Any individual edit turns the selection into Custom.
    public mutating func edit<Value>(_ keyPath: WritableKeyPath<ImageAdjustments, Value>, _ value: Value) {
        adjustments[keyPath: keyPath] = value
        customAdjustments = adjustments
        preset = .custom
    }

    /// Default values; the master switch stays where the user put it.
    public mutating func restoreDefaults() {
        let enabled = isEnabled
        self = EnhancementSettings()
        isEnabled = enabled
    }
}

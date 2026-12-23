// EnhancementSettingsView.swift
// SPDX-License-Identifier: MIT
// The "Image Enhancement" tab of the Settings window.

import SwiftUI
import TetherCamCore

struct EnhancementSettingsView: View {
    @EnvironmentObject private var controller: EnhancementController

    var body: some View {
        Form {
            Section {
                Toggle("Enable image enhancement", isOn: setting(\.isEnabled))
                    .toggleStyle(.switch)
                Label(statusText, systemImage: statusSymbol)
                    .font(.caption)
                    .foregroundStyle(controller.errorMessage != nil ? Color.red
                                     : controller.isActive ? Color.green : Color.secondary)
            }

            Group {
                Section("Look") {
                    Picker("Preset", selection: Binding(
                        get: { controller.settings.preset },
                        set: { preset in controller.update { $0.select(preset) } })) {
                        Text("Natural").tag(EnhancementPreset.natural)
                        Text("Low Light").tag(EnhancementPreset.lowLight)
                        Text("Studio").tag(EnhancementPreset.studio)
                        Text("Cool").tag(EnhancementPreset.cool)
                        Text("Custom").tag(EnhancementPreset.custom)
                    }
                    .pickerStyle(.segmented)

                    Picker("Noise reduction", selection: adjustment(\.noiseReduction)) {
                        Text("Off").tag(NoiseReductionLevel.off)
                        Text("Fast").tag(NoiseReductionLevel.fast)
                        Text("Balanced").tag(NoiseReductionLevel.balanced)
                        Text("Quality").tag(NoiseReductionLevel.quality)
                    }

                    DisclosureGroup("Image adjustments") {
                        slider("Color temperature", \.temperature, -1...1)
                        slider("Tint", \.tint, -1...1)
                        slider("Exposure (EV)", \.exposure, -2...2)
                        slider("Shadows", \.shadows, -1...1)
                        slider("Highlights", \.highlights, -1...1)
                        slider("Contrast", \.contrast, 0.5...1.5)
                        slider("Saturation", \.saturation, 0...2)
                        slider("Sharpness", \.sharpness, 0...1)
                    }
                }

                Section("Performance") {
                    Picker("Target frame rate", selection: setting(\.targetFrameRate)) {
                        Text("Match source").tag(TargetFrameRate.matchSource)
                        Text("30 FPS").tag(TargetFrameRate.fps30)
                        Text("60 FPS").tag(TargetFrameRate.fps60)
                    }
                    Picker("Processing resolution", selection: setting(\.resolution)) {
                        Text("Match source").tag(ProcessingResolution.matchSource)
                        Text("1080p").tag(ProcessingResolution.p1080)
                        Text("720p").tag(ProcessingResolution.p720)
                    }
                    Text("The frame rate is a limit: frames are never invented. The TetherCam camera "
                         + "currently delivers at most 30 FPS, so 60 FPS does not raise it. "
                         + "The output stays 1920×1080 at every processing resolution.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!controller.settings.isEnabled)

            if controller.isActive {
                Section("Live readout") {
                    LabeledContent("Processing FPS", value: String(format: "%.1f", controller.stats.processingFPS))
                    LabeledContent("Average processing time",
                                   value: String(format: "%.1f ms", controller.stats.averageMilliseconds))
                    LabeledContent("Dropped frames", value: "\(controller.stats.droppedFrames)")
                    LabeledContent("Skipped by frame limit", value: "\(controller.stats.rateLimitedFrames)")
                    LabeledContent("Failed (sent unprocessed)", value: "\(controller.stats.failedFrames)")
                    LabeledContent("Processing resolution", value: controller.stats.resolution)
                    Text("Dropped frames also rise while no app is using the TetherCam camera. That is normal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("Restore defaults") { controller.update { $0.restoreDefaults() } }
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                controller.refreshStats()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var statusText: String {
        if let error = controller.errorMessage { return "Unavailable, original video is sent. \(error)" }
        if controller.isActive { return "Enhancement is active" }
        if controller.settings.isEnabled { return "Starting…" }
        return "Off: original video, no processing"
    }

    private var statusSymbol: String {
        if controller.errorMessage != nil { return "exclamationmark.triangle.fill" }
        return controller.isActive ? "checkmark.circle.fill" : "circle"
    }

    private func setting<Value>(_ keyPath: WritableKeyPath<EnhancementSettings, Value>) -> Binding<Value> {
        Binding(get: { controller.settings[keyPath: keyPath] },
                set: { value in controller.update { $0[keyPath: keyPath] = value } })
    }

    private func adjustment<Value>(_ keyPath: WritableKeyPath<ImageAdjustments, Value>) -> Binding<Value> {
        Binding(get: { controller.settings.adjustments[keyPath: keyPath] },
                set: { value in controller.update { $0.edit(keyPath, value) } })
    }

    private func slider(_ title: String, _ keyPath: WritableKeyPath<ImageAdjustments, Double>,
                        _ range: ClosedRange<Double>) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: adjustment(keyPath), in: range)
                Text(String(format: "%.2f", controller.settings.adjustments[keyPath: keyPath]))
                    .font(.caption.monospacedDigit())
                    .frame(width: 40, alignment: .trailing)
            }
        }
    }
}

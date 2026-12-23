// EnhancementController.swift
// SPDX-License-Identifier: MIT
// Persists the enhancement settings and creates or removes the engine. While the
// switch is off there is no engine, no Metal object and no per-frame work.

import Foundation
import OSLog
import TetherCamContract
import TetherCamCore

@MainActor
final class EnhancementController: ObservableObject {
    static let settingsKey = "imageEnhancement"

    @Published private(set) var settings: EnhancementSettings
    @Published private(set) var stats = EnhancementStats()
    @Published private(set) var isActive = false
    @Published private(set) var errorMessage: String?

    private var engine: EnhancementEngine?
    private var isStarting = false
    private weak var pipeline: CameraPipeline?
    private let defaults: UserDefaults
    private let log = Logger(subsystem: TetherCamContract.hostBundleID, category: "enhancement")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = defaults.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode(EnhancementSettings.self, from: $0) }
            ?? EnhancementSettings()
        apply()
    }

    /// Called for every new pipeline (launch, connection mode change).
    func attach(_ pipeline: CameraPipeline) {
        self.pipeline = pipeline
        pipeline.enhancer = engine
    }

    func update(_ mutate: (inout EnhancementSettings) -> Void) {
        var new = settings
        mutate(&new)
        guard new != settings else { return }
        settings = new
        if let data = try? JSONEncoder().encode(new) {
            defaults.set(data, forKey: Self.settingsKey)
        }
        apply()
    }

    func refreshStats() {
        guard let engine else { return }
        stats = engine.snapshot()
    }

    private func apply() {
        guard settings.isEnabled else {
            // Invalidate first so an in-flight frame cannot follow a newer one.
            engine?.invalidate()
            pipeline?.enhancer = nil
            engine = nil
            isActive = false
            errorMessage = nil
            stats = EnhancementStats()
            return
        }
        if let engine {
            engine.settings = settings
        } else {
            startEngine()
        }
    }

    /// Frames keep the original path until the engine is ready, or for good if
    /// it cannot be created.
    private func startEngine() {
        guard !isStarting else { return }
        isStarting = true
        errorMessage = nil
        let initial = settings
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try EnhancementEngine(settings: initial) }
            }.value
            guard let self else { return }
            self.isStarting = false
            guard self.settings.isEnabled else { return }
            switch result {
            case .success(let engine):
                engine.settings = self.settings
                self.engine = engine
                self.pipeline?.enhancer = engine
                self.isActive = true
            case .failure(let error):
                self.errorMessage = "\(error)"
                self.log.error("enhancement unavailable: \(String(describing: error))")
            }
        }
    }
}

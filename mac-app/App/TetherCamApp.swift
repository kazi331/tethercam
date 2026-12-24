// TetherCamApp.swift
// TetherCam for macOS: menu bar host for the iPhone USB camera.
// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Bernhard Goetzendorfer

import AppKit
import Combine
import SwiftUI

@main
struct TetherCamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // The pipeline starts with the app, not when the popover first opens.
        AppState.shared.start()
    }

    var body: some Scene {
        // The menu bar item and popover are owned by AppDelegate. SwiftUI still
        // needs one scene; this one stays empty and has no menu command.
        Settings { EmptyView() }
            .commands { CommandGroup(replacing: .appSettings) {} }
    }
}

/// Hosts `MenuBarView` in an `NSPopover` to get the open animation and to
/// control the window shadow, which `MenuBarExtra` does not offer.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var subscriptions = Set<AnyCancellable>()

    private var popoverWindow: NSWindow? { popover.contentViewController?.view.window }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "camera", accessibilityDescription: "TetherCam")
        item.button?.target = self
        item.button?.action = #selector(toggle)
        self.item = item

        let host = NSHostingController(rootView: MenuBarView().environmentObject(AppState.shared))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        // Content changes resize the popover; reapply the shadow fix then.
        NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)
            .sink { [weak self] note in
                guard let self, (note.object as? NSWindow) === self.popoverWindow else { return }
                self.removeShadow()
            }
            .store(in: &subscriptions)

        // Close the popover when Settings, the setup guide or an alert opens.
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .sink { [weak self] note in
                guard let self, self.popover.isShown,
                      let window = note.object as? NSWindow,
                      window !== self.popoverWindow,
                      window.styleMask.contains(.titled) else { return }
                self.popover.performClose(nil)
            }
            .store(in: &subscriptions)
    }

    @objc private func toggle() {
        guard let button = item?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        AppState.shared.refreshDevicePresence()
        NSApplication.shared.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popoverWindow?.makeKey()
        popoverWindow?.makeFirstResponder(nil)
        removeShadow()
    }

    func popoverDidShow(_ notification: Notification) {
        removeShadow()
    }

    private func removeShadow() {
        popoverWindow?.hasShadow = false
        popoverWindow?.invalidateShadow()
    }
}
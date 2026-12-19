//
//  PartyBoxApp.swift
//  PartyBox
//
//  Created by Harold Martin on 9/2/26.
//

import SwiftUI
import PartyNet
import PartySession

#if os(macOS)
import AppKit

@MainActor
final class PartyBoxApplicationLifecycle {
    let coordinator: HostCoordinator
    private var startupTask: Task<Void, Never>?

    init(coordinator: HostCoordinator) {
        self.coordinator = coordinator
    }

    @discardableResult
    func start() -> Task<Void, Never> {
        if let startupTask { return startupTask }
        let task = Task { @MainActor [coordinator] in
            await coordinator.start()
        }
        startupTask = task
        return task
    }

    func cancel() {
        startupTask?.cancel()
    }

    func stop() async {
        let activeStartup = startupTask
        startupTask = nil
        activeStartup?.cancel()
        await activeStartup?.value
        await coordinator.stopForApplicationTermination()
    }
}

@MainActor
final class ApplicationTerminationGate {
    enum BeginResult: Equatable {
        case started
        case alreadyPending
        case alreadyFinished
    }

    private var shutdownTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var didReply = false

    func begin(
        timeout: Duration,
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        shutdown: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor () -> Void
    ) -> BeginResult {
        if didReply { return .alreadyFinished }
        guard shutdownTask == nil else { return .alreadyPending }
        shutdownTask = Task { @MainActor [weak self] in
            await shutdown()
            self?.finish(reply: reply)
        }
        timeoutTask = Task { @MainActor [weak self] in
            do {
                try await sleep(timeout)
            } catch {
                return
            }
            self?.finish(reply: reply)
        }
        return .started
    }

    private func finish(reply: @MainActor () -> Void) {
        guard !didReply else { return }
        didReply = true
        shutdownTask?.cancel()
        timeoutTask?.cancel()
        shutdownTask = nil
        timeoutTask = nil
        reply()
    }
}

@MainActor
private final class PartyBoxApplicationDelegate: NSObject, NSApplicationDelegate {
    private let lifecycle: PartyBoxApplicationLifecycle
    private let terminationGate = ApplicationTerminationGate()
    private var window: NSWindow?

    override init() {
        preparePartyNetLiveClock()
        lifecycle = PartyBoxApplicationLifecycle(coordinator: HostCoordinator())
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let contentView = ContentView(coordinator: lifecycle.coordinator)
        let hostingView = NSHostingView(rootView: contentView)
        var contentSize = NSSize(width: 1_280, height: 720)
#if DEBUG
        if lifecycle.coordinator.configuration.isUITesting,
           ProcessInfo.processInfo.arguments.contains("--compact-host-window") {
            contentSize = NSSize(width: 960, height: 540)
        }
#endif
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PartyBox"
        window.contentView = hostingView
        window.contentMinSize = NSSize(width: 960, height: 540)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        self.window = window

        NSApplication.shared.unhide(nil)
        NSApplication.shared.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        lifecycle.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        lifecycle.cancel()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let result = terminationGate.begin(
            timeout: .seconds(10),
            shutdown: { [lifecycle] in await lifecycle.stop() },
            reply: { sender.reply(toApplicationShouldTerminate: true) }
        )
        switch result {
        case .started, .alreadyPending:
            return .terminateLater
        case .alreadyFinished:
            return .terminateNow
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
#endif

#if os(macOS)
@main
enum PartyBoxApp {
    static func main() {
        CrashReporting.start(app: "partybox")
        let application = NSApplication.shared
        let applicationDelegate = PartyBoxApplicationDelegate()
        application.delegate = applicationDelegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(applicationDelegate) {
            application.run()
        }
    }
}
#else
import UIKit

@main
struct PartyBoxApp: App {
    @State private var coordinator: HostCoordinator
    @State private var isDisplayViewVisible = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        CrashReporting.start(app: "partybox")
        preparePartyNetLiveClock()
        _coordinator = State(initialValue: HostCoordinator())
    }

    var body: some Scene {
        WindowGroup {
            let displayWake = coordinator.displayWake()
            ContentView(coordinator: coordinator)
                .onAppear {
                    isDisplayViewVisible = true
                    updateDisplayScene(for: scenePhase)
                }
                .onDisappear {
                    isDisplayViewVisible = false
                    updateDisplayScene(for: scenePhase)
                }
                .onChange(of: scenePhase) { _, phase in
                    updateDisplayScene(for: phase)
                }
                .onChange(of: displayWake) { _, _ in
                    updateDisplayIdleTimer()
                }
                .task(id: displayWake) {
                    guard case .grace(let deadline) = displayWake else { return }
                    await coordinator.runDisplayWakeGraceTimer(for: deadline)
                }
                .task {
                    await coordinator.start()
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(3_600)) } catch { break }
                    }
                    await coordinator.stop()
                }
        }
    }

    private func updateDisplayScene(for phase: ScenePhase) {
        let sceneState: HostCoordinator.DisplaySceneState = switch phase {
        case .active: .active
        case .inactive: .inactive
        case .background: .hidden
        @unknown default: .hidden
        }
        coordinator.displaySceneState = isDisplayViewVisible ? sceneState : .hidden
        updateDisplayIdleTimer()
    }

    private func updateDisplayIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = coordinator.displayWake() != .off
    }
}
#endif

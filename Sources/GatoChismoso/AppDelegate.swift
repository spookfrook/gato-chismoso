import AppKit
import Combine
import SwiftUI
import UserNotifications

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

@MainActor
final class GatoChismosoAppDelegate: NSObject, NSApplicationDelegate {
    private let settings = SettingsStore()
    private lazy var model = AppModel(settings: settings)
    private var statusItem: NSStatusItem!
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    private let statusMenuItem = NSMenuItem(title: "Listo", action: nil, keyEquivalent: "")
    private let startMenuItem = NSMenuItem(title: "Empezar grabacion", action: #selector(startRecording), keyEquivalent: "r")
    private let stopMenuItem = NSMenuItem(title: "Detener grabacion", action: #selector(stopRecording), keyEquivalent: "s")
    private let quitMenuItem = NSMenuItem(title: "Salir", action: #selector(quit), keyEquivalent: "q")

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureNotifications()
        configureStatusItem()
        bindState()
        model.refreshConfiguration()

        if settings.onboardingCompleted {
            showMainWindow()
        } else {
            showOnboarding()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshConfiguration()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if settings.onboardingCompleted {
            showMainWindow()
        } else {
            showOnboarding()
        }
        return true
    }

    private func configureNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func configureStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusIcon(recording: false)

        let menu = NSMenu()
        let showItem = NSMenuItem(title: "Mostrar Gato Chismoso", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        startMenuItem.target = self
        stopMenuItem.target = self
        stopMenuItem.isEnabled = false
        menu.addItem(startMenuItem)
        menu.addItem(stopMenuItem)
        menu.addItem(.separator())

        let recordings = NSMenuItem(title: "Abrir grabaciones", action: #selector(openRecordings), keyEquivalent: "o")
        recordings.target = self
        menu.addItem(recordings)
        let transcripts = NSMenuItem(title: "Abrir transcripts", action: #selector(openTranscripts), keyEquivalent: "t")
        transcripts.target = self
        menu.addItem(transcripts)
        let settingsItem = NSMenuItem(title: "Configuracion...", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        quitMenuItem.target = self
        menu.addItem(quitMenuItem)
        statusItem.menu = menu
    }

    private func bindState() {
        model.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in self?.updateMenu(for: phase) }
            .store(in: &cancellables)

        model.$statusText
            .receive(on: RunLoop.main)
            .sink { [weak self] status in self?.statusMenuItem.title = status }
            .store(in: &cancellables)

        settings.$alwaysOnTop
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                self?.mainWindow?.level = enabled ? .floating : .normal
            }
            .store(in: &cancellables)

        model.$urgentWarning
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] warning in
                self?.deliverWarning(warning)
                DispatchQueue.main.async { self?.model.urgentWarning = nil }
            }
            .store(in: &cancellables)
    }

    @objc func showMainWindow() {
        if mainWindow == nil {
            let root = MainView(
                model: model,
                settings: settings,
                openSettings: { [weak self] in self?.showSettings() }
            )
            let controller = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: controller)
            window.title = "Gato Chismoso"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 560, height: 590))
            window.minSize = NSSize(width: 520, height: 540)
            window.maxSize = NSSize(width: 680, height: 760)
            window.isReleasedWhenClosed = false
            window.level = settings.alwaysOnTop ? .floating : .normal
            window.center()
            mainWindow = window
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            let root = SettingsView(
                model: model,
                settings: settings,
                repeatTutorial: { [weak self] in self?.repeatTutorial() }
            )
            let window = NSWindow(contentViewController: NSHostingController(rootView: root))
            window.title = "Configuracion de Gato Chismoso"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func showOnboarding() {
        if onboardingWindow == nil {
            let root = OnboardingView(
                model: model,
                settings: settings,
                onFinish: { [weak self] in
                    self?.onboardingWindow?.close()
                    self?.showMainWindow()
                }
            )
            let window = NSWindow(contentViewController: NSHostingController(rootView: root))
            window.title = "Bienvenido a Gato Chismoso"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            onboardingWindow = window
        }
        onboardingWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func repeatTutorial() {
        settings.onboardingCompleted = false
        settings.onboardingStep = 0
        settingsWindow?.close()
        onboardingWindow = nil
        showOnboarding()
    }

    @objc private func startRecording() {
        showMainWindow()
        model.startRecording()
    }

    @objc private func stopRecording() {
        showMainWindow()
        model.stopRecording()
    }

    @objc private func openRecordings() {
        model.openRecordings()
    }

    @objc private func openTranscripts() {
        model.openTranscripts()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func updateMenu(for phase: RecordingPhase) {
        let recording = phase == .recording
        startMenuItem.isEnabled = !recording && !phase.isBusy
        stopMenuItem.isEnabled = recording
        quitMenuItem.isEnabled = !recording && !phase.isBusy
        updateStatusIcon(recording: recording)
    }

    private func updateStatusIcon(recording: Bool) {
        let image = NSImage(systemSymbolName: "cat.fill", accessibilityDescription: "Gato Chismoso")
        image?.isTemplate = true
        statusItem?.button?.image = image
        statusItem?.button?.imagePosition = .imageOnly
        statusItem?.button?.contentTintColor = recording ? .systemRed : .labelColor
        statusItem?.button?.toolTip = recording ? "Gato Chismoso esta grabando" : "Gato Chismoso"
    }

    private func deliverWarning(_ warning: String) {
        let content = UNMutableNotificationContent()
        content.title = "Gato Chismoso necesita atencion"
        content.body = warning
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }
}

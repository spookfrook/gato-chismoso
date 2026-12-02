import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

@MainActor
final class GatoChismosoAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let settings: SettingsStore = {
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--preview-directory"), args.indices.contains(index + 1) {
            let root = URL(fileURLWithPath: args[index + 1], isDirectory: true)
            let defaults = UserDefaults(suiteName: "com.spookfrook.gatochismoso.UXPreview")!
            defaults.set(root.appendingPathComponent("audio").path, forKey: "recordingsDirectory")
            defaults.set(root.appendingPathComponent("text").path, forKey: "transcriptsDirectory")
            defaults.set("none", forKey: "transcriptionProvider")
            defaults.set(true, forKey: "onboardingCompleted")
            return SettingsStore(defaults: defaults)
        }
        return SettingsStore()
    }()
    private lazy var model = AppModel(settings: settings)
    private var statusItem: NSStatusItem!
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private let transcriptViewerController = TranscriptViewerWindowController()
    private let markerShortcut = MarkerShortcut()
    private var triedMarkerShortcut = false
    private var pendingMoments: [URL] = []
    private var isReadyToOpenMoments = false
    private var cancellables: Set<AnyCancellable> = []
    private var captureOutageActive = false
    private var terminationReplyPending = false
    private var stopRequestedForTermination = false
    private var transcriptionCancellationRequestedForTermination = false

    private let statusMenuItem = NSMenuItem(title: "Listo", action: nil, keyEquivalent: "")
    private let startMenuItem = NSMenuItem(title: "Empezar grabacion", action: #selector(startRecording), keyEquivalent: "r")
    private let stopMenuItem = NSMenuItem(title: "Detener grabacion", action: #selector(stopRecording), keyEquivalent: "s")
    private let mainStartMenuItem = NSMenuItem(title: "Empezar grabacion", action: #selector(startRecording), keyEquivalent: "r")
    private let mainStopMenuItem = NSMenuItem(title: "Detener grabacion", action: #selector(stopRecording), keyEquivalent: "s")
    private let quitMenuItem = NSMenuItem(title: "Salir", action: #selector(quit), keyEquivalent: "q")

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureMainMenu()
        configureNotifications()
        configureStatusItem()
        bindState()
        settings.$appearancePreference
            .sink { value in
                NSApplication.shared.appearance = value == "light" ? NSAppearance(named: .aqua)
                    : value == "dark" ? NSAppearance(named: .darkAqua) : nil
            }.store(in: &cancellables)
        model.refreshConfiguration()

        if settings.onboardingCompleted {
            showMainWindow()
        } else {
            showOnboarding()
        }
        isReadyToOpenMoments = true
        let queued = pendingMoments
        pendingMoments.removeAll()
        for url in queued { openMoment(url) }
        DispatchQueue.main.async { [weak self] in self?.offerInterruptedRecovery() }
    }

    /// A crash, forced quit or power loss leaves the raw capture in Application Support. Offer it
    /// back at launch instead of leaving it to the `recover` CLI command.
    private func offerInterruptedRecovery() {
        let pending = CaptureRecovery.pendingSessions()
        guard !pending.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let list = pending.map { "• \($0.title ?? $0.baseName), \(formatter.string(from: $0.lastWrite))" }
            .joined(separator: "\n")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = pending.count == 1
            ? "Gato se cerró mientras grababa"
            : "Gato se cerró mientras grababa \(pending.count) conversaciones"
        alert.informativeText = "\(list)\n\nEl audio capturado hasta ese momento sigue guardado. Al recuperarlo aparece en la Biblioteca."
        alert.addButton(withTitle: "Recuperar audio")
        alert.addButton(withTitle: "Ahora no")
        // The prompt appears at launch, often while the user is typing elsewhere. A stray Return
        // must not answer it, so neither button has a key equivalent.
        alert.buttons.forEach { $0.keyEquivalent = "" }
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task { @MainActor in
            var restored = 0
            var notes: [String] = []
            for session in pending {
                let name = session.title ?? session.baseName
                do {
                    let result = try await CaptureRecovery.restore(session)
                    restored += 1
                    notes.append(contentsOf: result.warnings.dropFirst().map { "\(name): \($0)" })
                } catch {
                    notes.append("\(name): \(error.localizedDescription)")
                }
            }
            NotificationCenter.default.post(name: .gatoLibraryChanged, object: nil)
            let done = NSAlert()
            done.alertStyle = restored == pending.count ? .informational : .warning
            done.messageText = restored == pending.count
                ? (restored == 1 ? "Grabación recuperada" : "\(restored) grabaciones recuperadas")
                : "Recuperé \(restored) de \(pending.count) grabaciones"
            done.informativeText = notes.isEmpty
                ? "Ya está en la Biblioteca, como audio sin texto."
                : notes.joined(separator: "\n")
            done.runModal()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let moments = urls.filter { $0.scheme?.lowercased() == "gato-chismoso" }
        guard isReadyToOpenMoments else { pendingMoments.append(contentsOf: moments); return }
        for url in moments { openMoment(url) }
    }

    private func openMoment(_ url: URL) {
        transcriptViewerController.openMoment(url, transcriptsDirectory: settings.transcriptsDirectory,
                                              recordingsDirectory: settings.recordingsDirectory, renameBlocked: renameIsBlocked,
                                              onRename: { [weak self] in self?.model.applyConversationRename($0) })
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshConfiguration()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        if settings.onboardingCompleted {
            showMainWindow()
        } else {
            showOnboarding()
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if transcriptViewerController.isRenamingFiles {
            sender.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Se esta renombrando una conversacion"
            alert.informativeText = "Espera a que termine para salir sin dejar archivos a medio mover."
            alert.addButton(withTitle: "Seguir abierto")
            alert.runModal()
            return .terminateCancel
        }

        if terminationReplyPending {
            return .terminateLater
        }

        if !phaseNeedsSafeTermination(model.phase), model.hasActiveTranscriptions {
            sender.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Hay una transcripcion en curso"
            alert.informativeText = "Si sales ahora, la transcripcion se cancelara. El audio ya esta guardado."
            alert.addButton(withTitle: "Cancelar transcripcion y salir")
            alert.addButton(withTitle: "Seguir abierto")
            guard alert.runModal() == .alertFirstButtonReturn else {
                return .terminateCancel
            }
            terminationReplyPending = true
            stopRequestedForTermination = false
            transcriptionCancellationRequestedForTermination = false
            advancePendingTermination(for: model.phase)
            return .terminateLater
        }

        guard phaseNeedsSafeTermination(model.phase) else {
            return .terminateNow
        }

        sender.activate(ignoringOtherApps: true)
        let alert = terminationAlert(for: model.phase)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return .terminateCancel
        }

        terminationReplyPending = true
        stopRequestedForTermination = false
        transcriptionCancellationRequestedForTermination = false
        model.suppressPendingTranscriptionForTermination()
        DispatchQueue.main.async { [weak self] in
            self?.advancePendingTermination(for: self?.model.phase ?? .failed)
        }
        return .terminateLater
    }

    private func configureMainMenu() {
        let mainMenu = NSMenu(title: "Main Menu")

        let appMenuItem = NSMenuItem()
        appMenuItem.title = "Gato Chismoso"
        let appMenu = NSMenu(title: "Gato Chismoso")
        appMenu.addItem(menuItem(
            title: "Acerca de Gato Chismoso",
            action: #selector(showAbout),
            keyEquivalent: "",
            target: self
        ))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem(
            title: "Configuracion...",
            action: #selector(showSettings),
            keyEquivalent: ",",
            target: self
        ))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem(
            title: "Ocultar Gato Chismoso",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h",
            target: NSApplication.shared
        ))
        appMenu.addItem(menuItem(
            title: "Ocultar otros",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h",
            modifiers: [.command, .option],
            target: NSApplication.shared
        ))
        appMenu.addItem(menuItem(
            title: "Mostrar todo",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: "",
            target: NSApplication.shared
        ))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem(
            title: "Salir de Gato Chismoso",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q",
            target: NSApplication.shared
        ))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let recordingMenuItem = NSMenuItem()
        recordingMenuItem.title = "Grabacion"
        let recordingMenu = NSMenu(title: "Grabacion")
        mainStartMenuItem.target = self
        mainStopMenuItem.target = self
        mainStopMenuItem.isEnabled = false
        recordingMenu.addItem(mainStartMenuItem)
        recordingMenu.addItem(mainStopMenuItem)
        addCallActions(to: recordingMenu)
        recordingMenu.addItem(.separator())
        recordingMenu.addItem(menuItem(
            title: "Leer transcripts",
            action: #selector(openTranscripts),
            keyEquivalent: "t",
            target: self
        ))
        recordingMenuItem.submenu = recordingMenu
        mainMenu.addItem(recordingMenuItem)

        let editMenuItem = NSMenuItem()
        editMenuItem.title = "Edicion"
        let editMenu = NSMenu(title: "Edicion")
        editMenu.addItem(menuItem(title: "Deshacer", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(menuItem(
            title: "Rehacer",
            action: Selector(("redo:")),
            keyEquivalent: "z",
            modifiers: [.command, .shift]
        ))
        editMenu.addItem(.separator())
        editMenu.addItem(menuItem(title: "Cortar", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(menuItem(title: "Copiar", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(menuItem(title: "Pegar", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(menuItem(
            title: "Seleccionar todo",
            action: #selector(NSStandardKeyBindingResponding.selectAll(_:)),
            keyEquivalent: "a"
        ))
        editMenu.addItem(.separator())
        editMenu.addItem(menuItem(
            title: "Buscar en transcripts",
            action: #selector(focusTranscriptSearch),
            keyEquivalent: "f",
            target: self
        ))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        windowMenuItem.title = "Ventana"
        let windowMenu = NSMenu(title: "Ventana")
        windowMenu.addItem(menuItem(
            title: "Cerrar ventana",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        ))
        windowMenu.addItem(menuItem(
            title: "Minimizar",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        ))
        windowMenu.addItem(menuItem(
            title: "Zoom",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        ))
        windowMenu.addItem(.separator())
        windowMenu.addItem(menuItem(
            title: "Traer todo al frente",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        ))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApplication.shared.mainMenu = mainMenu
        NSApplication.shared.windowsMenu = windowMenu
    }

    private func menuItem(
        title: String,
        action: Selector?,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags = [.command],
        target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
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
        addCallActions(to: menu)
        menu.addItem(.separator())

        let recordings = NSMenuItem(title: "Abrir grabaciones", action: #selector(openRecordings), keyEquivalent: "o")
        recordings.target = self
        menu.addItem(recordings)
        let renamePrevious = NSMenuItem(
            title: "Nombrar grabacion anterior...",
            action: #selector(renamePreviousRecording),
            keyEquivalent: ""
        )
        renamePrevious.target = self
        menu.addItem(renamePrevious)
        let transcripts = NSMenuItem(title: "Leer transcripts", action: #selector(openTranscripts), keyEquivalent: "t")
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
            .sink { [weak self] phase in
                self?.updateMenu(for: phase)
                self?.updateRenameAvailability()
                self?.advancePendingTermination(for: phase)
            }
            .store(in: &cancellables)

        model.$healthChecks
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateMenu(for: self.model.phase)
            }
            .store(in: &cancellables)

        model.$isNamingConversation
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateMenu(for: self.model.phase)
            }
            .store(in: &cancellables)

        model.$transcriptionJobs
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateRenameAvailability()
                self.advancePendingTermination(for: self.model.phase)
            }
            .store(in: &cancellables)

        settings.$onboardingCompleted
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateMenu(for: self.model.phase)
            }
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

        model.$captureOutage
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] outage in
                guard let self else { return }
                self.captureOutageActive = outage
                self.updateStatusIcon(recording: self.model.phase == .recording)
                if outage {
                    // Beep local: suena aunque macOS suprima las notificaciones
                    // (p. ej. mientras compartes pantalla en una reunion).
                    NSSound.beep()
                }
            }
            .store(in: &cancellables)


    }

    @objc func showMainWindow() {
        if mainWindow == nil {
            let root = MainView(
                model: model,
                settings: settings,
                openSettings: { [weak self] in self?.showSettings() },
                openTranscript: { [weak self] url in
                    guard let self else { return }
                    self.transcriptViewerController.show(
                        transcriptsDirectory: self.settings.transcriptsDirectory,
                        recordingsDirectory: self.settings.recordingsDirectory,
                        selecting: url,
                        renameBlocked: self.renameIsBlocked,
                        onRename: { [weak self] result in
                            self?.model.applyConversationRename(result)
                        }
                    )
                },
                openTranscriptLibrary: { [weak self] in
                    guard let self else { return }
                    self.transcriptViewerController.show(
                        transcriptsDirectory: self.settings.transcriptsDirectory,
                        recordingsDirectory: self.settings.recordingsDirectory,
                        renameBlocked: self.renameIsBlocked,
                        onRename: { [weak self] result in
                            self?.model.applyConversationRename(result)
                        }
                    )
                },
                renamePreviousRecording: { [weak self] in self?.renamePreviousRecording() }
            )
            let controller = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: controller)
            window.title = "Gato Chismoso"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 1100, height: 780))
            window.contentMinSize = NSSize(width: 800, height: 580)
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
        guard settings.onboardingCompleted else {
            showOnboarding()
            return
        }
        showMainWindow()
        model.requestRecordingStart()
    }

    @objc private func stopRecording() {
        showMainWindow()
        model.stopRecording()
    }

    private func addCallActions(to menu: NSMenu) {
        menu.addItem(menuItem(title: "Transcribir hasta aquí", action: #selector(transcribeSoFar), keyEquivalent: "t", modifiers: [.command, .shift], target: self))
        menu.addItem(menuItem(title: "Marca esto", action: #selector(markMoment), keyEquivalent: "", target: self))
    }

    @objc private func transcribeSoFar() {
        showMainWindow()
        model.transcribeSoFar()
    }

    @objc private func markMoment() { model.markMoment() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(transcribeSoFar): return model.canTranscribeSoFar
        case #selector(markMoment), #selector(stopRecording): return model.isRecording
        case #selector(startRecording): return settings.onboardingCompleted && model.canStartRecording
        default: return true
        }
    }

    @objc private func openRecordings() {
        model.openRecordings()
    }

    @objc private func renamePreviousRecording() {
        guard !renameIsBlocked else {
            showRenameError("Espera a que termine la grabacion o transcripcion actual.")
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Elige una grabacion de Gato Chismoso"
        panel.message = "Puedes elegir el audio final o una de sus pistas."
        panel.prompt = "Elegir"
        panel.directoryURL = settings.recordingsDirectory
        if let m4aType = UTType(filenameExtension: "m4a") {
            panel.allowedContentTypes = [m4aType]
        }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let referenceURL = panel.url else { return }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Nombra esta conversacion"
        alert.informativeText = "Se renombraran juntos todos sus archivos vinculados. Las rutas antiguas dejaran de funcionar."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "Ej. Demo con Alex"
        field.setAccessibilityLabel("Nombre de la conversacion")
        alert.accessoryView = field
        alert.addButton(withTitle: "Guardar nombre")
        alert.addButton(withTitle: "Cancelar")
        var title = ""
        var attemptedEmptyName = false
        while title.isEmpty {
            alert.informativeText = attemptedEmptyName
                ? "Escribe un nombre para continuar. La seleccion del audio se conservara."
                : "Se renombraran juntos todos sus archivos vinculados. Las rutas antiguas dejaran de funcionar."
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            title = ConversationName.normalizedTitle(field.stringValue)
            if title.isEmpty {
                attemptedEmptyName = true
                NSSound.beep()
            }
        }

        do {
            let result = try ConversationLibrary.rename(
                referenceURL: referenceURL,
                recordingsDirectory: settings.recordingsDirectory,
                transcriptsDirectory: settings.transcriptsDirectory,
                to: title
            )
            model.applyConversationRename(result)
            if let transcriptURL = result.transcriptURL {
                transcriptViewerController.show(
                    transcriptsDirectory: settings.transcriptsDirectory,
                    recordingsDirectory: settings.recordingsDirectory,
                    selecting: transcriptURL,
                    renameBlocked: renameIsBlocked,
                    onRename: { [weak self] result in
                        self?.model.applyConversationRename(result)
                    }
                )
            } else if let audioURL = result.audioURL {
                NSWorkspace.shared.activateFileViewerSelecting([audioURL])
            }
        } catch {
            showRenameError(error.localizedDescription)
        }
    }

    @objc private func openTranscripts() {
        transcriptViewerController.show(
            transcriptsDirectory: settings.transcriptsDirectory,
            recordingsDirectory: settings.recordingsDirectory,
            renameBlocked: renameIsBlocked,
            onRename: { [weak self] result in
                self?.model.applyConversationRename(result)
            }
        )
    }

    @objc private func focusTranscriptSearch() {
        transcriptViewerController.show(
            transcriptsDirectory: settings.transcriptsDirectory,
            recordingsDirectory: settings.recordingsDirectory,
            focusSearch: true,
            renameBlocked: renameIsBlocked,
            onRename: { [weak self] result in
                self?.model.applyConversationRename(result)
            }
        )
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func showAbout() {
        NSApplication.shared.orderFrontStandardAboutPanel(nil)
    }

    private func updateMenu(for phase: RecordingPhase) {
        let recording = phase == .recording
        if recording && !triedMarkerShortcut {
            triedMarkerShortcut = true
            if !markerShortcut.register(mark: { [weak self] in self?.model.markMoment() }) {
                model.liveWarning = "El atajo ⌃⌥⌘G está ocupado. Puedes usar Marca esto en la mesa o en el menú de Gato."
            }
        } else if !recording && triedMarkerShortcut {
            markerShortcut.unregister()
            triedMarkerShortcut = false
        }
        startMenuItem.isEnabled = settings.onboardingCompleted
            && model.overallHealth != .blocked
            && !recording
            && !phase.isBusy
            && !model.isNamingConversation
        mainStartMenuItem.isEnabled = startMenuItem.isEnabled
        stopMenuItem.isEnabled = recording
        mainStopMenuItem.isEnabled = recording
        quitMenuItem.isEnabled = true
        updateStatusIcon(recording: recording)
    }

    private var renameIsBlocked: Bool {
        model.isRecording || model.phase.isBusy || model.hasActiveTranscriptions
    }

    private func updateRenameAvailability() {
        transcriptViewerController.setRenameBlocked(renameIsBlocked)
    }

    private func updateStatusIcon(recording: Bool) {
        let outage = captureOutageActive && recording
        let state: GatoStatusIcon.State = outage ? .outage : (recording ? .recording : .idle)
        statusItem?.button?.image = GatoStatusIcon.image(state: state)
        statusItem?.button?.imagePosition = .imageOnly
        statusItem?.button?.contentTintColor = nil
        statusItem?.button?.toolTip = outage
            ? "Se cayo una fuente de audio; Gato Chismoso esta reconectando"
            : (recording ? "Gato Chismoso esta grabando" : "Gato Chismoso")
        statusItem?.button?.setAccessibilityLabel("Gato Chismoso")
        statusItem?.button?.setAccessibilityValue(
            outage ? "Grabando con una fuente caida" : (recording ? "Grabando" : "Listo")
        )
    }

    private func phaseNeedsSafeTermination(_ phase: RecordingPhase) -> Bool {
        phase == .recording || phase.isBusy
    }

    private func terminationAlert(for phase: RecordingPhase) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch phase {
        case .recording:
            alert.messageText = "Hay una grabacion en curso"
            alert.informativeText = "Gato Chismoso la detendra y esperara a guardar el audio antes de cerrar."
            alert.addButton(withTitle: "Detener y salir")
            alert.addButton(withTitle: "Seguir grabando")
        case .starting:
            alert.messageText = "Se esta preparando una grabacion"
            alert.informativeText = "Gato Chismoso esperara a que empiece, la detendra y guardara el resultado antes de cerrar."
            alert.addButton(withTitle: "Guardar y salir")
            alert.addButton(withTitle: "Seguir abierto")
        case .processing:
            alert.messageText = "Se esta guardando la grabacion"
            alert.informativeText = "Gato Chismoso esperara a terminar de guardar el audio antes de cerrar."
            alert.addButton(withTitle: "Esperar y salir")
            alert.addButton(withTitle: "Seguir abierto")
        default:
            break
        }
        if model.hasActiveTranscriptions {
            alert.informativeText += " Las transcripciones en segundo plano se cancelaran despues de guardar el audio."
        }
        return alert
    }

    private func advancePendingTermination(for phase: RecordingPhase) {
        guard terminationReplyPending else { return }
        switch phase {
        case .starting, .processing:
            break
        case .recording:
            guard !stopRequestedForTermination else { return }
            stopRequestedForTermination = true
            model.stopRecording(transcribeAfterStop: false)
        case .idle, .complete, .failed:
            if model.hasActiveTranscriptions {
                guard !transcriptionCancellationRequestedForTermination else { return }
                transcriptionCancellationRequestedForTermination = true
                model.cancelAllTranscriptions()
                return
            }
            terminationReplyPending = false
            stopRequestedForTermination = false
            transcriptionCancellationRequestedForTermination = false
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
    }

    private func deliverWarning(_ warning: String) {
        let content = UNMutableNotificationContent()
        content.title = "Gato Chismoso"
        content.body = warning
        content.sound = .default
        // Intenta atravesar la supresion de notificaciones que macOS activa
        // mientras se comparte pantalla; sin el entitlement se degrada solo.
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    private func showRenameError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "No pude renombrar la conversacion"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

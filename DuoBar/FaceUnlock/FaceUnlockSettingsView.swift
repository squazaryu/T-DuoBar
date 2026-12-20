import AppKit
import Carbon.HIToolbox
import SwiftUI

/// «Разблокировка» in the T-DuoBar settings window, in the Face Lab visual
/// language: face sample, saved Mac password and the lock-screen button.
struct FaceUnlockSettingsView: View {
    @ObservedObject var controller: FaceUnlockController
    @ObservedObject var unlocker: UnlockCoordinator
    @ObservedObject var vault: CredentialVault
    @State private var password = ""
    @State private var editing = false
    @State private var confirmForget = false
    @State private var confirmDeleteSample = false
    @State private var recordingShortcut = false
    @State private var shortcutHint: String?
    @State private var shortcutMonitor: Any?
    @State private var enrolling = false

    init(controller: FaceUnlockController) {
        self.controller = controller
        _unlocker = ObservedObject(wrappedValue: controller.unlocker)
        _vault = ObservedObject(wrappedValue: controller.vault)
    }

    private var user: String { NSUserName() }

    var body: some View {
        Group {
            if enrolling {
                enrollmentStage
            } else {
                cards
            }
        }
        .onChange(of: controller.phase) { _, value in
            if value == .enrolled { enrolling = true }
        }
        .onDisappear {
            stopShortcutRecording()
            if controller.isBusy { controller.cancel() }
        }
        .alert("Забыть пароль?", isPresented: $confirmForget) {
            Button("Отмена", role: .cancel) {}
            Button("Забыть", role: .destructive) {
                _ = unlocker.setEnabled(false)
                vault.forget()
                editing = false
                password = ""
            }
        } message: {
            Text("Шифротекст и ключ в связке ключей будут удалены. Кнопка разблокировки на экране входа больше не появится.")
        }
        .alert("Удалить образец лица?", isPresented: $confirmDeleteSample) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                _ = unlocker.setEnabled(false)
                controller.clearSample()
            }
        } message: {
            Text("Образец и его ключ будут удалены с этого Mac. Лицо придётся записать заново.")
        }
    }

    // MARK: - Cards

    private var cards: some View {
        ScrollView(.vertical) {
            VStack(spacing: 18) {
                if let diagnostics = controller.lastUnlockDiagnostics {
                    UnlockScanDiagnosticsView(diagnostics: diagnostics)
                }
                HStack(alignment: .top, spacing: 18) {
                    VStack(spacing: 18) {
                        sampleCard
                        passwordCard
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    automationCard
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 10)
            .padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
    }

    private var sampleCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeader(icon: "person.crop.circle.fill", title: "Образец лица")
            HStack(spacing: 8) {
                Image(systemName: controller.hasReference ? "checkmark.seal.fill" : "circle.dashed")
                    .foregroundStyle(controller.hasReference ? LabStyle.ice : Color.white.opacity(0.38))
                Text(controller.hasReference ? "Образец записан" : "Образец не записан")
                    .font(.system(size: 15, weight: .semibold))
            }
            Text(controller.hasReference
                 ? "Он хранится зашифрованным на этом Mac и восстанавливается при запуске T-DuoBar."
                 : "Запишите лицо один раз: T-DuoBar попросит описать носом круг и моргнуть.")
                .font(.system(size: 13)).foregroundStyle(LabStyle.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if controller.hasReference {
                    Button("Записать заново") { startEnrollment() }
                        .buttonStyle(LabAction(compact: true))
                        .accessibilityIdentifier("unlock.sample.record")
                    Spacer(minLength: 4)
                    Button("Удалить") { confirmDeleteSample = true }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(LabStyle.quiet)
                        .accessibilityIdentifier("unlock.sample.delete")
                } else {
                    Button("Записать образец") { startEnrollment() }
                        .buttonStyle(LabAction(primary: true, compact: true))
                        .accessibilityIdentifier("unlock.sample.record")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .labSurface(padding: 20)
    }

    // MARK: - Password

    private var passwordCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeader(icon: "key.horizontal.fill", title: "Пароль Mac")
            Text("Учётная запись «\(user)»")
                .font(.system(size: 13)).foregroundStyle(LabStyle.quiet)
            if vault.hasStoredPassword && !editing {
                storedPassword
            } else {
                passwordForm
            }
            if let message = vault.message {
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(vault.messageIsError ? Color.orange : LabStyle.ice)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("unlock.password.message")
            }
            footnote("Пароль шифруется AES-GCM ключом из связки ключей этого Mac. На диск пишется только шифротекст.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .labSurface(padding: 20)
    }

    private var storedPassword: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: vault.isStale ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                    .foregroundStyle(vault.isStale ? Color.orange : LabStyle.ice)
                Text(vault.isStale ? "Пароль помечен как неверный" : "Пароль сохранён")
                    .font(.system(size: 15, weight: .semibold))
            }
            Text("Он будет введён, если сравнение лица на экране входа пройдёт успешно.")
                .font(.system(size: 13)).foregroundStyle(LabStyle.text)
                .fixedSize(horizontal: false, vertical: true)
            if vault.keyMissing {
                Text("Ключ шифрования не найден на этом Mac. Сохраните пароль заново.")
                    .font(.system(size: 12)).foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if vault.isStale {
                Text("Экран не разблокировался с этим паролем. Если пароль менялся, сохраните новый.")
                    .font(.system(size: 12)).foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Изменить пароль") {
                    editing = true
                    password = ""
                    vault.clearMessage()
                }
                .buttonStyle(LabAction(compact: true))
                Spacer(minLength: 4)
                if vault.working { ProgressView().controlSize(.small) }
                Button("Забыть") { confirmForget = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LabStyle.quiet)
            }
        }
    }

    private var passwordForm: some View {
        VStack(alignment: .leading, spacing: 9) {
            if editing {
                Text("Новый пароль заменит сохранённый.").font(.system(size: 12)).foregroundStyle(LabStyle.text)
            }
            SecureField("Пароль учётной записи macOS", text: $password)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 11).fill(.white.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(LabStyle.border, lineWidth: 0.8))
                .onSubmit { save() }
                .accessibilityIdentifier("unlock.password.field")
            Text("Перед сохранением пароль проверяется у локальной учётной записи. Открытый пароль на диск не пишется.")
                .font(.system(size: 12)).foregroundStyle(LabStyle.quiet)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(vault.hasStoredPassword ? "Заменить пароль" : "Проверить и сохранить") { save() }
                    .buttonStyle(LabAction(primary: true, compact: true))
                    .disabled(password.isEmpty || vault.working)
                    .accessibilityIdentifier("unlock.password.save")
                if editing && vault.hasStoredPassword {
                    Button("Отмена") {
                        editing = false
                        password = ""
                        vault.clearMessage()
                    }
                    .buttonStyle(LabAction(compact: true))
                }
                if vault.working { ProgressView().controlSize(.small) }
            }
        }
    }

    private func save() {
        let entered = password
        guard !entered.isEmpty else { return }
        if vault.save(entered) {
            password = ""
            editing = false
            _ = unlocker.setEnabled(true)
            if !unlocker.accessibilityGranted {
                _ = KeystrokeInjector.promptForAccessibility()
                unlocker.refreshAccessibility()
            }
        }
    }

    // MARK: - Automation

    private var automationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeader(icon: "lock.open.fill", title: "Кнопка на экране блокировки")
            if unlocker.isEnabled { phaseRow }
            toggleRow
            checklist
            if !unlocker.accessibilityGranted { accessibilityControls }
            if !unlocker.cameraAuthorized { cameraControls }
            shortcutControls
            if !LockScreenOverlayController.isSupported {
                Text("Наложение на экран блокировки недоступно в этой версии macOS — кнопка не появится.")
                    .font(.system(size: 12)).foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status = unlocker.statusMessage {
                Text(status)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LabStyle.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("unlock.status")
            }
            footnote("Порог: SFace ≥ 0,60 · форма ≤ 0,075 · Vision ≤ 0,50. Удобство, не замена Touch ID.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .labSurface(padding: 20)
    }

    private var phaseRow: some View {
        HStack(spacing: 9) {
            Image(systemName: phaseIcon).foregroundStyle(LabStyle.ice)
            Text(phaseTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
        }
        .accessibilityElement(children: .combine)
    }

    private var phaseIcon: String {
        switch unlocker.phase {
        case .inactive: "pause.circle"
        case .waiting: unlocker.isReady ? "lock.display" : "exclamationmark.circle"
        case .ready: "faceid"
        case .scanning: "viewfinder"
        case .submitting: "keyboard"
        case .problem: "exclamationmark.triangle"
        }
    }

    private var phaseTitle: String {
        switch unlocker.phase {
        case .inactive: "Кнопка разблокировки выключена"
        case .waiting: unlocker.isReady ? "Ждём блокировку экрана" : "Не хватает условий"
        case .ready: "Кнопка на экране блокировки"
        case .scanning: "Сканируем лицо…"
        case .submitting: "Вводим пароль…"
        case .problem(let reason): reason
        }
    }

    private var toggleRow: some View {
        Button {
            _ = unlocker.setEnabled(!unlocker.isEnabled)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Кнопка «Разблокировать по лицу»")
                        .font(.system(size: 14, weight: .semibold))
                    Text(unlocker.isEnabled
                         ? "Включено. Заблокируйте экран (⌃⌘Q) — кнопка появится на экране входа."
                         : "Выключено. Обычный вход и Touch ID работают как раньше.")
                        .font(.system(size: 12)).foregroundStyle(LabStyle.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Capsule()
                    .fill(unlocker.isEnabled ? LabStyle.ice : Color.white.opacity(0.16))
                    .frame(width: 44, height: 26)
                    .overlay(alignment: unlocker.isEnabled ? .trailing : .leading) {
                        Circle()
                            .fill(unlocker.isEnabled ? Color(red: 0.02, green: 0.11, blue: 0.19) : Color.white.opacity(0.85))
                            .frame(width: 20, height: 20)
                            .padding(3)
                    }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!unlocker.isEnabled && !unlocker.canEnable)
        .opacity(!unlocker.isEnabled && !unlocker.canEnable ? 0.55 : 1)
        .accessibilityLabel("Кнопка «Разблокировать по лицу»")
        .accessibilityValue(unlocker.isEnabled ? "включено" : "выключено")
        .accessibilityIdentifier("unlock.toggle")
    }

    private var checklist: some View {
        let items = unlocker.requirements
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                HStack(spacing: 7) {
                    Image(systemName: item.ok ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12))
                        .foregroundStyle(item.ok ? LabStyle.ice : Color.white.opacity(0.38))
                    Text(item.title)
                        .font(.system(size: 12.5))
                        .foregroundStyle(item.ok ? LabStyle.text : LabStyle.quiet)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var accessibilityControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Разрешение «Универсальный доступ»: Системные настройки → Конфиденциальность и безопасность.")
                .font(.system(size: 12)).foregroundStyle(LabStyle.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Запросить доступ") {
                    _ = KeystrokeInjector.promptForAccessibility()
                    unlocker.refreshAccessibility()
                }
                .buttonStyle(LabAction(compact: true))
                .accessibilityIdentifier("unlock.accessibility.request")
                Button("Открыть настройки") { openAccessibilitySettings() }
                    .buttonStyle(LabAction(compact: true))
            }
        }
    }

    private var cameraControls: some View {
        HStack(spacing: 8) {
            Text("Нет доступа к камере")
                .font(.system(size: 12)).foregroundStyle(LabStyle.text)
            Spacer(minLength: 0)
            Button("Запросить") { unlocker.requestCameraAccess() }
                .buttonStyle(LabAction(compact: true))
                .accessibilityIdentifier("unlock.camera.request")
            Button("Настройки") { openCameraSettings() }
                .buttonStyle(LabAction(compact: true))
        }
    }

    private func openCameraSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else { return }
        NSWorkspace.shared.open(url)
    }

    private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    private var shortcutControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "keyboard")
                    .font(.system(size: 12))
                    .foregroundStyle(unlocker.shortcutAvailable ? LabStyle.ice : Color.white.opacity(0.38))
                if recordingShortcut {
                    Text(shortcutHint ?? "Нажмите сочетание клавиш…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(LabStyle.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Отмена") { stopShortcutRecording() }
                        .buttonStyle(LabAction(compact: true))
                        .accessibilityIdentifier("unlock.shortcut.cancel")
                } else {
                    Text("\(unlocker.shortcut.display) на экране блокировки — как клик по вкладке")
                        .font(.system(size: 12.5))
                        .foregroundStyle(unlocker.shortcutAvailable ? LabStyle.text : LabStyle.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Изменить") { startShortcutRecording() }
                        .buttonStyle(LabAction(compact: true))
                        .accessibilityIdentifier("unlock.shortcut.edit")
                }
            }
            if !unlocker.shortcutAvailable {
                HStack(spacing: 8) {
                    Button("Разрешить «Мониторинг ввода»") { unlocker.requestShortcutAccess() }
                        .buttonStyle(LabAction(compact: true))
                        .accessibilityIdentifier("unlock.shortcut.request")
                    Button("Настройки") { openInputMonitoringSettings() }
                        .buttonStyle(LabAction(compact: true))
                }
                Text("Необязательно: на заблокированном экране macOS не отдаёт нажатия приложениям, поэтому срабатывает первое нажатие клавиши после паузы.")
                    .font(.system(size: 11)).foregroundStyle(LabStyle.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func startShortcutRecording() {
        stopShortcutRecording()
        shortcutHint = nil
        recordingShortcut = true
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handleShortcutEvent(event)
            return nil
        }
    }

    private func stopShortcutRecording() {
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = nil
        recordingShortcut = false
        shortcutHint = nil
    }

    private func handleShortcutEvent(_ event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape), UnlockShortcut.modifiers(of: event.modifierFlags).isEmpty {
            stopShortcutRecording()
            return
        }
        guard !UnlockShortcut.modifiers(of: event.modifierFlags).isEmpty else {
            shortcutHint = "Нужен хотя бы один из ⌘, ⌃, ⌥, ⇧"
            return
        }
        guard let shortcut = UnlockShortcut.from(keyCode: event.keyCode, flags: event.modifierFlags) else {
            shortcutHint = "Эту клавишу нельзя назначить. Попробуйте другую."
            return
        }
        unlocker.updateShortcut(shortcut)
        stopShortcutRecording()
    }

    private func openInputMonitoringSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Enrollment

    private func startEnrollment() {
        editing = false
        password = ""
        vault.clearMessage()
        enrolling = true
        controller.beginEnrollment()
    }

    private func cancelEnrollment() {
        controller.cancel()
        enrolling = false
    }

    private func finishEnrollment() {
        enrolling = false
        if vault.hasStoredPassword {
            _ = unlocker.setEnabled(true)
            if !unlocker.accessibilityGranted {
                _ = KeystrokeInjector.promptForAccessibility()
                unlocker.refreshAccessibility()
            }
        } else {
            editing = true
        }
    }

    private var enrollmentStage: some View {
        let capturing = controller.phase == .capturing
        return VStack(spacing: 0) {
            Spacer(minLength: 6)
            ScanOrb(size: capturing ? 300 : 262,
                    progress: Double(controller.sweepProgress.fraction),
                    directions: capturing ? controller.sweepProgress.directions : nil,
                    fractions: controller.sweepProgress.fractions,
                    activeDirection: controller.sweepProgress.activeDirection,
                    resting: !capturing, finished: controller.phase == .enrolled,
                    showRing: !capturing || (controller.preview?.reaction == .passed && controller.sweepProgress.isCentered)) {
                if capturing, let preview = controller.preview {
                    CameraSurface(preview: preview, drawPoints: true)
                } else if controller.phase == .enrolled {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 64, weight: .light))
                        .foregroundStyle(LabStyle.ice)
                } else if case .problem = controller.phase {
                    Image(systemName: "video.slash")
                        .font(.system(size: 58, weight: .light))
                        .foregroundStyle(LabStyle.periwinkle)
                } else {
                    ProgressView().controlSize(.large)
                }
            }
            .overlay(alignment: .bottom) {
                if capturing, controller.preview?.reaction == .passed, controller.sweepProgress.isCentered {
                    Text(controller.sweepProgress.fraction, format: .percent.precision(.fractionLength(0)))
                        .font(LabStyle.number)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.68), in: Capsule()).offset(y: -22)
                }
            }
            VStack(spacing: 8) {
                Text(enrollmentHeadline)
                    .font(.system(size: 26, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(enrollmentInstruction)
                    .font(.system(size: 15))
                    .foregroundStyle(LabStyle.text)
                    .frame(maxWidth: 520, minHeight: capturing ? 38 : 0)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 14)
            HStack(spacing: 12) {
                switch controller.phase {
                case .problem:
                    Button("Повторить") { controller.beginEnrollment() }
                        .buttonStyle(LabAction(primary: true))
                        .keyboardShortcut(.defaultAction)
                    Button("Назад") { cancelEnrollment() }
                        .buttonStyle(LabAction())
                case .enrolled:
                    Button(vault.hasStoredPassword ? "Готово" : "Сохранить пароль Mac") { finishEnrollment() }
                        .buttonStyle(LabAction(primary: true))
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("unlock.enroll.done")
                default:
                    Button("Отмена") { cancelEnrollment() }
                        .buttonStyle(LabAction())
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("unlock.enroll.cancel")
                }
            }
            .padding(.top, 18)
            Spacer(minLength: 6)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var enrollmentHeadline: String {
        switch controller.phase {
        case .idle, .enrolled:
            return "Запись образца"
        case .requestingPermission:
            return "Разрешите доступ к камере"
        case .starting:
            return "Включаем камеру"
        case .capturing:
            if controller.preview == nil { return "Ждём кадр" }
            let progress = controller.sweepProgress
            if progress.fraction == 1 { return "Завершите круг" }
            if !progress.isCentered { return "Смотрите прямо" }
            if progress.activeDirection == .down && controller.currentHint == nil { return "Удерживайте наклон" }
            if progress.directions.count == 3 { return "Остался один участок" }
            return "Медленно опишите носом круг"
        case .problem:
            return "Запись приостановлена"
        }
    }

    private var enrollmentInstruction: String {
        switch controller.phase {
        case .idle:
            return "Сначала смотрите прямо. Когда появится кольцо, плавно опишите носом круг за 6–8 секунд."
        case .requestingPermission: return "В окне macOS выберите, разрешить ли T-DuoBar съёмку."
        case .starting: return "Подождите, пока появится изображение."
        case .capturing:
            if controller.preview == nil { return "Камера пока не передала свежий кадр." }
            if let hint = controller.currentHint { return hint }
            let progress = controller.sweepProgress
            if !progress.isCentered { return "Записываем лицо анфас. Держите голову неподвижно до появления кольца." }
            let missing = FaceLabDirection.allCases.filter { !progress.directions.contains($0) }
            if missing.isEmpty { return "Доведите движение до начальной точки и плавно вернитесь в центр." }
            if let direction = progress.activeDirection, direction == .down || (progress.fractions[direction] ?? 0) > 0.08 {
                switch direction {
                case .up: return "Задержитесь чуть выше центра, пока верхний участок не станет зелёным."
                case .down: return "Смотрите в камеру ещё секунду."
                case .left: return "Сохраните поворот влево, пока участок кольца не станет зелёным."
                case .right: return "Сохраните поворот вправо, пока участок кольца не станет зелёным."
                }
            }
            if missing.count == 1, let last = missing.first {
                switch last {
                case .up: return "Слегка поднимите подбородок, чтобы заполнить верхний сектор."
                case .down: return "Слегка кивните, глядя в камеру. Лицо оставьте в центре."
                case .left: return "Направьте нос к левому краю кольца на экране."
                case .right: return "Направьте нос к правому краю кольца на экране."
                }
            }
            return "На каждом участке задержитесь примерно на секунду. Зелёные участки уже записаны."
        case .enrolled:
            var parts: [String] = []
            if let views = controller.template?.referenceViews { parts.append("Ракурсов в образце — \(views)") }
            if let quality = controller.captureQuality { parts.append("Качество кадра \(LabStyle.value(quality, places: 2)) из 1") }
            let tail = vault.hasStoredPassword
                ? "Образец сохранён зашифрованным на этом Mac. Можно включать кнопку разблокировки."
                : "Осталось сохранить пароль Mac — он понадобится для входа после совпадения лица."
            return parts.isEmpty ? tail : parts.joined(separator: " · ") + ". " + tail
        case .problem(let text):
            return text
        }
    }

    // MARK: - Pieces

    private func cardHeader(icon: String, title: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(LabStyle.ice)
                .frame(width: 32, height: 32)
                .background(.white.opacity(0.08), in: Circle())
            Text(title).font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(LabStyle.quiet)
            .fixedSize(horizontal: false, vertical: true)
    }
}

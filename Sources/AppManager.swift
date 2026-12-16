import SwiftUI
import Combine
import FamilyControls

@MainActor
final class AppManager: ObservableObject {
    @Published private(set) var bundleEntries: [AppEntry<String>] = []
    @Published private(set) var authorization: AuthorizationOutcome = .notDetermined
    @Published private(set) var diagnostic = "在此查看 App 限制提交结果。"
    @Published private(set) var authorizationIssue: String?
    @Published private(set) var requestOutstanding = false
    @Published private(set) var authorizationTimedOut = false
    @Published private(set) var authorizationSignatureMissing = false
    @Published private(set) var authorizationStageText = "尚未连接系统服务"
    @Published private(set) var storageHealthy = true
    @Published private(set) var policyReady = false
    @Published private(set) var policyBusy = false
    @Published private(set) var policyTimedOut = false
    @Published private(set) var policyIssue: String?
    private let policyWorker = AppPolicyWorker()
    private let authorizationProbe = AuthorizationProbe()
    private let approvalKey = "family-controls.previous-approval"
    private var authorizationObservation: AnyCancellable?

    private var authorizationCenter: AuthorizationCenter?
    private var managementVisible = false
    private var attemptedConnection = false

    var approved: Bool { authorization == .approved }
    var canRecheckAuthorization: Bool { authorizationCenter != nil }
    var authorizationText: String {
        if authorizationSignatureMissing { return "签名缺少权限" }
        if requestOutstanding { return authorizationTimedOut ? "等待系统响应" : "正在确认" }
        switch authorization {
        case .approved: return "已授权"
        case .denied: return "已拒绝"
        case .notDetermined: return previouslyApproved ? "待确认" : "未授权"
        }
    }
    private var previouslyApproved: Bool {
        UserDefaults.standard.bool(forKey: approvalKey)
    }

    func managementDidAppear() {
        managementVisible = true
        guard UIApplication.shared.applicationState == .active else { return }
        refreshAuthorization()
        // The saved flag is only a hint to reconnect once after PIN entry.
        // Neither a prompt's inactive/active cycle nor a sheet may start a retry loop.
        if previouslyApproved && !attemptedConnection && authorization == .notDetermined {
            connectAuthorization(automatic: true)
        }
    }

    func managementDidDisappear() {
        managementVisible = false
    }

    func requestAuthorization() {
        refreshAuthorization()
        guard !approved else { return }
        connectAuthorization(automatic: false)
    }

    func recheckAuthorization() {
        refreshAuthorization()
        if authorizationProbe.isPending {
            authorizationIssue = authorizationCenter == nil
                ? "系统授权中心仍未就绪。可以先管理列表，连接后会自动更新。"
                : "系统还没有返回授权结果。可以先管理列表，收到结果后会自动更新。"
        }
    }

    private func connectAuthorization(automatic: Bool) {
        guard !authorizationProbe.isPending, !authorizationSignatureMissing else { return }
        guard managementVisible, UIApplication.shared.applicationState == .active else { return }
        attemptedConnection = true
        let attempt = String(UUID().uuidString.prefix(8))
        let log = DiagnosticLog.shared
        let trigger = automatic ? "reconnect" : "manual"
        log.record("auth.\(attempt) started trigger=\(trigger) previous_approval=\(previouslyApproved) protected_data_available=\(UIApplication.shared.isProtectedDataAvailable)")
        authorizationProbe.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .progress(let stage):
                self.authorizationTimedOut = false
                self.authorizationIssue = nil
                self.requestOutstanding = true
                self.authorizationStageText = stage.rawValue
            case .timedOut(let stage):
                log.record("auth.\(attempt) stage.deadline.exceeded limit_s=6 stage=\(stage)")
                self.authorizationTimedOut = true
                self.recheckAuthorization()
            case .failed(let error):
                log.record("auth.\(attempt) ui.error domain=\((error as NSError).domain) code=\((error as NSError).code)")
                self.authorizationTimedOut = false
                self.requestOutstanding = false
                self.refreshAuthorization()
                if self.approved { return }
                if error is AuthorizationSigningError {
                    self.authorizationSignatureMissing = true
                    self.authorizationIssue = "当前签名缺少屏幕使用时间权限，请使用具备 Family Controls 权限的签名安装。"
                } else if error is CancellationError {
                    self.attemptedConnection = false
                    self.authorizationIssue = "连接已暂停，请在管理页重试。"
                } else {
                    self.authorizationIssue = "未能连接屏幕使用时间，请重试。\n\((error as NSError).domain) · \((error as NSError).code)"
                }
            case .completed(let outcome):
                log.record("auth.\(attempt) ui.completed outcome=\(outcome)")
                self.authorizationTimedOut = false
                self.requestOutstanding = false
                self.authorizationIssue = nil
                // Prefer the current value over an older worker snapshot.
                self.updateAuthorization(self.authorizationCenter.map { Self.outcome($0.authorizationStatus) } ?? outcome)
                if self.authorization == .notDetermined {
                    self.authorizationIssue = "系统尚未确认授权，请重试。"
                }
            }
        }
        authorizationProbe.start { [weak self] report in
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["CALCULATOR_TEST_AUTHORIZATION"] == "delayedApproval" {
                report(.requesting)
                try await Task.sleep(nanoseconds: 300_000_000)
                return .approved
            }
            #endif
            let signingState = InstalledSignature.current.familyControls
            log.record("auth.\(attempt) signing.check family_controls=\(signingState.rawValue)")
            guard signingState != .missing else { throw AuthorizationSigningError.missingFamilyControls }
            report(.initializing)
            log.record("auth.\(attempt) center.shared.begin")
            let center = AuthorizationCenter.shared
            log.record("auth.\(attempt) center.shared.end")
            let status = try await self?.prepareAuthorization(center)
            guard let status else { throw CancellationError() }
            if status == .approved || (automatic && status == .denied) { return status }
            report(.requesting)
            log.record("auth.\(attempt) request.individual.begin")
            do {
                try await center.requestAuthorization(for: .individual)
                log.record("auth.\(attempt) request.individual.end")
            } catch {
                var underlying: NSError? = error as NSError
                for depth in 0..<4 {
                    guard let current = underlying else { break }
                    log.record("auth.\(attempt) request.error depth=\(depth) domain=\(current.domain) code=\(current.code)")
                    underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError
                }
                throw error
            }
            report(.readingStatus)
            let outcome = await MainActor.run { Self.outcome(center.authorizationStatus) }
            log.record("auth.\(attempt) status.read.end status=\(outcome)")
            return outcome
        }
    }

    private static func outcome(_ status: AuthorizationStatus) -> AuthorizationOutcome {
        #if compiler(>=6.3)
        if #available(iOS 26.4, *), status == .approvedWithDataAccess { return .approved }
        #endif
        switch status {
        case .approved: return .approved
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    private func prepareAuthorization(_ center: AuthorizationCenter) throws -> AuthorizationOutcome {
        authorizationCenter = center
        observeAuthorization(center)
        let current = Self.outcome(center.authorizationStatus)
        DiagnosticLog.shared.record("auth.preflight status=\(current)")
        guard managementVisible, UIApplication.shared.applicationState == .active else {
            throw CancellationError()
        }
        return current
    }

    private func observeAuthorization(_ center: AuthorizationCenter) {
        guard authorizationObservation == nil else { return }
        authorizationObservation = center.$authorizationStatus.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshAuthorization() }
    }

    private func refreshAuthorization() {
        // Never initialize .shared on the main thread, even during a slow reconnect.
        guard let center = authorizationCenter else { return }
        let current = Self.outcome(center.authorizationStatus)
        let changed = authorization != current
        updateAuthorization(current)
        if current == .approved || (changed && current == .denied) {
            authorizationProbe.resolve(current)
        }
    }

    private func updateAuthorization(_ status: AuthorizationOutcome) {
        guard authorization != status else { return }
        authorization = status
        authorizationIssue = nil
        UserDefaults.standard.set(approved, forKey: approvalKey)
        DiagnosticLog.shared.record("auth.status.updated status=\(status)")
    }


    func loadPolicy() async {
        guard !policyReady else { return }
        await perform("load", message: "已读取本地管理记录。") { await policyWorker.load() }
    }

    func addBundleApp(identifier: String, name: String) async {
        guard storageHealthy else { return }
        await perform("bundle.add", message: "已添加，尚未施加限制。") {
            await policyWorker.editBundleApps { try $0.add(identifier: identifier, name: name) }
        }
    }

    func addCatalogApps(_ apps: [CatalogApp]) async {
        guard storageHealthy else { return }
        let additions = apps.map { (identifier: $0.id, name: $0.name) }
        await perform("bundle.catalog.add", message: "已保存所选 App，默认正常，尚未施加限制。") {
            await policyWorker.editBundleApps { try $0.addApps(additions) }
        }
    }

    func setBundleHidden(_ hidden: Bool, id: UUID) async {
        guard approved || !hidden else { return }
        await perform(hidden ? "bundle.hide" : "bundle.restore",
                      message: hidden ? "已提交隐藏请求，请到桌面确认效果。" : "已提交恢复请求，请到桌面确认效果。") {
            await policyWorker.editBundleApps { try $0.setHidden(hidden, id: id) }
        }
    }

    func removeBundleApp(id: UUID) async {
        await perform("bundle.remove", message: "已移除，并提交剩余 App 的隐藏设置。") {
            await policyWorker.editBundleApps { try $0.remove(id: id) }
        }
    }

    func restoreAll(forgetApps: Bool = false) async -> Bool {
        await perform(forgetApps ? "reset_list" : "restore",
                      message: forgetApps ? "已清空本地管理列表。" : "已请求解除本工具施加的全部限制。") {
            await policyWorker.restoreAll(forgetApps: forgetApps)
        }
    }

    func restoreLegacy() async {
        await perform("restore_legacy", message: "已清理旧选择器限制。") { await policyWorker.restoreLegacy() }
    }

    @discardableResult
    private func perform(_ operation: String, message: String,
                         work: () async -> AppPolicyWorker.Update) async -> Bool {
        guard !policyBusy else { return false }
        let log = DiagnosticLog.shared
        policyBusy = true
        policyTimedOut = false
        log.record("policy.operation.begin kind=\(operation)")
        let deadline = Task {
            do { try await Task.sleep(nanoseconds: 5_000_000_000) }
            catch { return }
            policyTimedOut = true
            log.record("policy.operation.slow kind=\(operation)")
        }
        let update = await work()
        deadline.cancel()
        bundleEntries = update.bundleEntries
        storageHealthy = update.storageError == nil
        policyReady = true
        policyBusy = false
        policyTimedOut = false
        let error = update.operationError ?? update.storageError
        let verification = update.restrictionWriteVerified.map { $0 ? "matched" : "mismatch" } ?? "not_checked"
        log.record("policy.operation.end kind=\(operation) count=\(update.bundleEntries.count) error=\(error != nil) verification=\(verification)")
        if let verified = update.restrictionWriteVerified {
            policyIssue = verified ? nil : "iOS 读回的限制与请求不一致。请导出诊断日志。"
            if !verified {
                diagnostic = error.map(describe) ?? "已记录请求。至少一项系统设置读回不匹配，请查看诊断日志中的写入结果。"
                return false
            }
        }
        diagnostic = error.map(describe) ?? message
        return error == nil
    }
    private func describe(_ error: Error) -> String {
        let e = error as NSError
        var text = "\(e.localizedDescription)\nDomain: \(e.domain)\nCode: \(e.code)"
        if let reason = e.localizedFailureReason { text += "\nReason: \(reason)" }
        if let suggestion = e.localizedRecoverySuggestion { text += "\nRecovery: \(suggestion)" }
        if let underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += "\nUnderlying: \(underlying.domain) / \(underlying.code): \(underlying.localizedDescription)"
        }
        return text + "\niOS \(UIDevice.current.systemVersion) · \(Bundle.main.bundleIdentifier ?? "unknown")"
    }
}

private enum AuthorizationSigningError: Error {
    case missingFamilyControls
}

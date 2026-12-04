import AppKit
import Foundation
import ServiceManagement

private struct RuntimeStatus {
    let pid: String
    let hasProxyEnvironment: Bool
    let mainIsBlank: Bool
    let proxyIsReady: Bool
    let proxyURL: String
    let appPath: String
    let configFile: String
    let agyCLIInstalled: Bool
    /// Why the proxy is unusable, when the engine reported a reason.
    let proxyError: String?

    init?(output: String) {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = String(parts[1])
        }

        guard values["PID"] != nil,
              values["PROXY_URL"] != nil,
              values["APP_PATH"] != nil else {
            return nil
        }

        self.pid = values["PID"] ?? ""
        self.hasProxyEnvironment = values["HAS_PROXY_ENV"] == "1"
        self.mainIsBlank = values["MAIN_BLANK"] == "1"
        self.proxyIsReady = values["PROXY_READY"] == "1"
        self.proxyURL = values["PROXY_URL"] ?? ""
        self.appPath = values["APP_PATH"] ?? ""
        self.configFile = values["CONFIG_FILE"] ?? ""
        self.agyCLIInstalled = values["AGY_CLI_INSTALLED"] == "1"
        self.proxyError = values["PROXY_ERROR"].flatMap { $0.isEmpty ? nil : $0 }
    }
}

private struct IPInfo {
    let isSuccess: Bool
    let address: String
    let location: String
    let provider: String
    let asn: String
    let networkType: String
    let source: String
    let error: String

    init?(output: String) {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = String(parts[1])
        }

        let status = values["IP_INFO_STATUS"] ?? ""
        guard !status.isEmpty else { return nil }

        self.isSuccess = status == "success"
        self.address = values["IP_ADDRESS"] ?? "未知"
        self.location = values["IP_LOCATION"] ?? "未知"
        self.provider = values["IP_PROVIDER"] ?? "未知"
        self.asn = values["IP_ASN"] ?? "未知"
        self.networkType = values["IP_NETWORK_TYPE"] ?? "未知"
        self.source = values["IP_INFO_SOURCE"] ?? "未知"
        self.error = values["IP_INFO_ERROR"] ?? "无法获取代理出口 IP 信息。"
    }

    static func failure(_ message: String) -> IPInfo {
        IPInfo(
            isSuccess: false,
            address: "未知",
            location: "未知",
            provider: "未知",
            asn: "未知",
            networkType: "未知",
            source: "未知",
            error: message
        )
    }

    private init(
        isSuccess: Bool,
        address: String,
        location: String,
        provider: String,
        asn: String,
        networkType: String,
        source: String,
        error: String
    ) {
        self.isSuccess = isSuccess
        self.address = address
        self.location = location
        self.provider = provider
        self.asn = asn
        self.networkType = networkType
        self.source = source
        self.error = error
    }

    var menuTitle: String {
        isSuccess ? "IP 信息: \(address) · \(location) · \(networkType)" : "IP 信息: 获取失败"
    }
}

/// Decides whether a failure dialog is due.
///
/// Extracted as a pure function so the rule is executable in tests: the menu bar
/// has no test harness of its own, and a static grep cannot prove that a repeated
/// failure is actually suppressed.
enum AlertGate {
    /// True when `reason` differs from the last presented reason. A recovered or
    /// changed situation clears the latch at its call sites, which re-arms this.
    static func shouldPresent(reason: String, lastPresented: String?) -> Bool {
        guard !reason.isEmpty else { return false }
        return lastPresented != reason
    }
}

/// Decides when an Antigravity exit really ends the current launch attempt.
///
/// `com.google.antigravity` is shared by the app, its Squirrel update relay and
/// Electron helpers. After the 2.38.0 update the relay announced a launch and
/// exited 0.12 s later while the real app was still coming up. The menu bar read
/// that pair as a failed launch, killed the healthy process through automatic
/// recovery and started it again -- six rounds in two minutes, each one closing
/// the window the user had just seen.
///
/// Extracted as pure rules so the behaviour is executable in tests, the same way
/// AlertGate is: a static grep cannot prove that a 120 ms process no longer ends
/// a session.
enum LaunchLifecycle {
    /// A process that lived shorter than this is a relaunch helper, not the app.
    static let transientLifetime: TimeInterval = 1
    /// How long the status probe gets to confirm that nothing is left behind.
    static let terminationGrace: TimeInterval = 2

    /// True when the process lived too briefly to have been the app itself.
    static func isTransient(lifetime: TimeInterval) -> Bool {
        lifetime >= 0 && lifetime < transientLifetime
    }

    /// True once an observed exit is confirmed by the status probe.
    ///
    /// Both windows must elapse: the grace period after the exit, and the full
    /// launch observation window. Sharing the observation window keeps this in
    /// agreement with the "no main process showed up" rule that runs when no
    /// exit notification ever arrives.
    static func confirmsExit(
        launchStartedAt: Date,
        exitObservedAt: Date,
        now: Date,
        observationTimeout: TimeInterval
    ) -> Bool {
        now.timeIntervalSince(exitObservedAt) >= terminationGrace
            && now.timeIntervalSince(launchStartedAt) >= observationTimeout
    }
}

private final class FileLogger {
    private let queue = DispatchQueue(label: "io.github.antigravity-proxy.menubar.log")
    private let fileURL: URL

    init() {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AntigravityProxy", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.fileURL = directory.appendingPathComponent("menubar.log")
    }

    func write(_ message: String) {
        let line = "[\(Self.timestamp())] \(message)\n"
        queue.async { [fileURL] in
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: fileURL.path),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

private enum ServiceState {
    case checking
    case waitingForProxy(proxyReady: Bool)
    case managed
    case launching
    case autoRecovering
    case restartRequired
    case failed(String)
    case error(String)

    var menuTitle: String {
        switch self {
        case .checking:
            return "正在检查 Antigravity 状态…"
        case .waitingForProxy(let ready):
            return ready ? "Antigravity 未运行，代理端口正常" : "Antigravity 未运行，代理端口不可用"
        case .managed:
            return "Antigravity 已使用代理"
        case .launching:
            return "正在启动 / 重启 Antigravity…"
        case .autoRecovering:
            return "检测到未代理的 Antigravity，正在自动接管…"
        case .restartRequired:
            return "Antigravity 需要安全重启以应用代理"
        case .failed(let message):
            return "启动失败：\(message)"
        case .error(let message):
            return message
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let logger = FileLogger()
    private var statusItem: NSStatusItem!
    private var statusMenuItem: NSMenuItem!
    private var proxyMenuItem: NSMenuItem!
    private var ipInfoMenuItem: NSMenuItem!
    private var ipAddressMenuItem: NSMenuItem!
    private var ipLocationMenuItem: NSMenuItem!
    private var ipProviderMenuItem: NSMenuItem!
    private var ipASNMenuItem: NSMenuItem!
    private var ipNetworkTypeMenuItem: NSMenuItem!
    private var ipSourceMenuItem: NSMenuItem!
    private var ipErrorMenuItem: NSMenuItem!
    private var ipRefreshMenuItem: NSMenuItem!
    private var ipRefreshButton: NSButton!
    private var failureDetailMenuItem: NSMenuItem!
    private var primaryMenuItem: NSMenuItem!
    private var agyCLIMenuItem: NSMenuItem!
    private var loginMenuItem: NSMenuItem!
    private var refreshTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private let activeRefreshInterval: TimeInterval = 1
    private let directLaunchObservationTimeout: TimeInterval = 6
    private let passiveRefreshInterval: TimeInterval = 20
    private let ipInfoRefreshInterval: TimeInterval = 300
    private let ipInfoFailureRetryInterval: TimeInterval = 30

    private var engineURL: URL?
    private var statusProcess: Process?
    private var ipInfoProcess: Process?
    private var operationProcess: Process?
    private var state: ServiceState = .checking
    private var lastProxyURL = "正在检测…"
    private var lastConfigFile = ""
    private var lastStatusError: String?
    private var lastProxyReady = false
    private var lastIPInfo: IPInfo?
    private var lastIPInfoAttemptAt: Date?

    private var watchedPID: String?
    private var watchedSince: Date?
    private var launchObservationStartedAt: Date?
    /// When an exit arrived while a launch was still pending. The failure itself
    /// is recorded later, after LaunchLifecycle.confirmsExit() and the probe.
    private var startupTerminationObservedAt: Date?
    /// PIDs that appeared without us. A set rather than a single value: an
    /// update handover runs the app and its relay with different PIDs at the same
    /// time, and keeping only the last one dropped the real app when the relay
    /// exited first.
    private var directLaunchPIDs: Set<String> = []
    /// Launch time per PID, so an exit can be told apart from a relaunch helper.
    private var processLaunchTimes: [String: Date] = [:]
    private var promptedExistingPID: String?
    private var autoRecoverySuppressed = false
    private var lastFailureDetail: String?
    // Every failure reason already presented as a dialog. Polling runs every
    // 1-20s, so an ungated alert re-opened one modal dialog per cycle and made
    // the rest of the menu unusable.
    private var presentedFailureReason: String?
    private var agyCLIInstalled = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        engineURL = Bundle.main.resourceURL?.appendingPathComponent("AntigravityProxy")
        configureStatusItem()
        updateInterface()

        logger.write("Menu bar app started. engine=\(engineURL?.path ?? "missing")")
        registerWorkspaceNotifications()
        scheduleRefresh(after: 1)
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        statusProcess?.terminate()
        ipInfoProcess?.terminate()
        operationProcess?.terminate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem.button?.performClick(nil)
        return true
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshLoginItemState()
        refreshStatus()
        refreshIPInfoIfNeeded()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateInterface()
    }

    private func registerWorkspaceNotifications() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.handleWorkspaceNotification(notification, launched: true)
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.handleWorkspaceNotification(notification, launched: false)
        })
    }

    private func handleWorkspaceNotification(_ notification: Notification, launched: Bool) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleIdentifier = application.bundleIdentifier else {
            return
        }

        guard bundleIdentifier == "com.google.antigravity" else { return }

        let pid = String(application.processIdentifier)
        let now = Date()
        logger.write("Antigravity \(launched ? "launch" : "exit") detected (pid \(pid))")

        if launched {
            autoRecoverySuppressed = false
            lastFailureDetail = nil
            watchedPID = nil
            watchedSince = nil
            startupTerminationObservedAt = nil
            pruneLaunchTimes(now: now)
            processLaunchTimes[pid] = now
            // A launch we started ourselves is not an observation target; the
            // engine already owns its lifecycle and reports the outcome.
            if operationProcess == nil {
                directLaunchPIDs.insert(pid)
                launchObservationStartedAt = now
                state = .checking
                updateInterface()
            } else {
                launchObservationStartedAt = nil
            }
            scheduleRefresh(after: 1.5)
            return
        }

        directLaunchPIDs.remove(pid)
        if promptedExistingPID == pid {
            promptedExistingPID = nil
        }

        // A relaunch helper shares the bundle id and lives for a fraction of a
        // second. Its exit says nothing about the app the user is waiting for,
        // so it must not touch the pending launch observation.
        let lifetime = processLaunchTimes.removeValue(forKey: pid).map { now.timeIntervalSince($0) }
        if let lifetime, LaunchLifecycle.isTransient(lifetime: lifetime) {
            logger.write("Ignoring transient Antigravity process exit after \(Int(lifetime * 1000)) ms")
            return
        }

        let stateWasPending: Bool
        switch state {
        case .checking, .launching:
            stateWasPending = true
        default:
            stateWasPending = false
        }
        let startupWasPending = operationProcess == nil && launchObservationStartedAt != nil && stateWasPending

        // Never fail on the notification alone. The exit may belong to a process
        // that was handing the launch to another; only the engine's probe can
        // say that no Antigravity main process is left. Record when the exit was
        // seen and let handleStatusOutput() decide, after the grace window.
        if startupWasPending {
            startupTerminationObservedAt = now
            state = .checking
            updateInterface()
            logger.write("Antigravity exit during startup; waiting \(LaunchLifecycle.terminationGrace)s for the status probe to confirm")
            scheduleRefresh(after: LaunchLifecycle.terminationGrace)
            return
        }

        // Not a pending launch: this was the app closing normally. Drop the
        // observation so a later empty poll reports "not running" instead of a
        // stale launch failure.
        launchObservationStartedAt = nil
        startupTerminationObservedAt = nil
        scheduleRefresh(after: 0.5)
    }

    private func pruneLaunchTimes(now: Date) {
        guard processLaunchTimes.count > 8 else { return }
        processLaunchTimes = processLaunchTimes.filter { now.timeIntervalSince($0.value) < 120 }
    }

    private func scheduleRefresh(after delay: TimeInterval) {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: max(0.1, delay), repeats: false) { [weak self] _ in
            self?.refreshTimer = nil
            self?.refreshStatus()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func configureStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.image = Self.makeStatusBarIcon()
        statusItem.button?.toolTip = "Antigravity Proxy"

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        statusMenuItem = NSMenuItem(title: "正在检查…", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        proxyMenuItem = NSMenuItem(title: "代理: 正在检测…", action: nil, keyEquivalent: "")
        proxyMenuItem.isEnabled = false
        menu.addItem(proxyMenuItem)

        ipInfoMenuItem = NSMenuItem(title: "IP 信息: 等待代理…", action: nil, keyEquivalent: "")
        let ipInfoMenu = NSMenu()
        ipInfoMenu.autoenablesItems = false

        ipAddressMenuItem = Self.makeDisabledMenuItem(title: "IP 地址: 等待代理…")
        ipInfoMenu.addItem(ipAddressMenuItem)
        ipLocationMenuItem = Self.makeDisabledMenuItem(title: "位置: 等待代理…")
        ipInfoMenu.addItem(ipLocationMenuItem)
        ipProviderMenuItem = Self.makeDisabledMenuItem(title: "服务商: 等待代理…")
        ipInfoMenu.addItem(ipProviderMenuItem)
        ipASNMenuItem = Self.makeDisabledMenuItem(title: "线路: 等待代理…")
        ipInfoMenu.addItem(ipASNMenuItem)
        ipNetworkTypeMenuItem = Self.makeDisabledMenuItem(title: "网络类型: 等待代理…")
        ipInfoMenu.addItem(ipNetworkTypeMenuItem)
        ipSourceMenuItem = Self.makeDisabledMenuItem(title: "数据来源: ip-api.com")
        ipInfoMenu.addItem(ipSourceMenuItem)
        ipErrorMenuItem = Self.makeDisabledMenuItem(title: "")
        ipErrorMenuItem.isHidden = true
        ipInfoMenu.addItem(ipErrorMenuItem)

        ipInfoMenu.addItem(.separator())
        ipRefreshMenuItem = NSMenuItem()
        let ipRefreshButtonContainer = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 38))
        ipRefreshButton = NSButton(title: "刷新 IP 信息", target: self, action: #selector(refreshIPInfo(_:)))
        ipRefreshButton.frame = NSRect(x: 12, y: 5, width: 236, height: 28)
        ipRefreshButton.bezelStyle = .rounded
        ipRefreshButton.isBordered = true
        ipRefreshButton.alignment = .center
        ipRefreshButton.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        ipRefreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新")
        ipRefreshButton.imagePosition = .imageLeading
        ipRefreshButton.setButtonType(.momentaryPushIn)
        ipRefreshButton.autoresizingMask = [.width]
        ipRefreshButtonContainer.addSubview(ipRefreshButton)
        ipRefreshMenuItem.view = ipRefreshButtonContainer
        ipRefreshMenuItem.isEnabled = true
        ipInfoMenu.addItem(ipRefreshMenuItem)

        ipInfoMenuItem.submenu = ipInfoMenu
        menu.addItem(ipInfoMenuItem)

        failureDetailMenuItem = NSMenuItem(title: "查看失败详情", action: #selector(showFailureDetail(_:)), keyEquivalent: "")
        failureDetailMenuItem.target = self
        failureDetailMenuItem.isHidden = true
        menu.addItem(failureDetailMenuItem)

        menu.addItem(.separator())

        primaryMenuItem = NSMenuItem(title: "启动 / 重启 Antigravity", action: #selector(primaryAction(_:)), keyEquivalent: "")
        primaryMenuItem.target = self
        menu.addItem(primaryMenuItem)

        agyCLIMenuItem = NSMenuItem(title: "启动 Antigravity CLI（代理模式）", action: #selector(launchAgyCLI(_:)), keyEquivalent: "")
        agyCLIMenuItem.target = self
        menu.addItem(agyCLIMenuItem)

        let checkItem = NSMenuItem(title: "检查代理和 Google 连通性", action: #selector(checkProxy(_:)), keyEquivalent: "")
        checkItem.target = self
        menu.addItem(checkItem)

        let refreshItem = NSMenuItem(title: "重新检查状态", action: #selector(refreshNow(_:)), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        loginMenuItem = NSMenuItem(title: "登录时启动", action: #selector(toggleLoginItem(_:)), keyEquivalent: "")
        loginMenuItem.target = self
        menu.addItem(loginMenuItem)

        menu.addItem(.separator())

        let logsItem = NSMenuItem(title: "打开日志目录", action: #selector(openLogs(_:)), keyEquivalent: "")
        logsItem.target = self
        menu.addItem(logsItem)

        let configItem = NSMenuItem(title: "编辑代理配置", action: #selector(openConfig(_:)), keyEquivalent: "")
        configItem.target = self
        menu.addItem(configItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Antigravity Proxy", action: #selector(quit(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshLoginItemState()
    }

    private func updateInterface() {
        statusItem.button?.toolTip = state.menuTitle
        statusMenuItem.title = state.menuTitle
        proxyMenuItem.title = "代理: \(lastProxyURL)"
        updateIPInfoInterface()
        failureDetailMenuItem.isHidden = lastFailureDetail == nil && lastStatusError == nil
        if operationProcess != nil {
            primaryMenuItem.title = "停止当前任务"
        } else if autoRecoverySuppressed {
            primaryMenuItem.title = "重新尝试启动 Antigravity"
        } else if case .restartRequired = state {
            primaryMenuItem.title = "安全重启 Antigravity 以应用代理"
        } else {
            primaryMenuItem.title = "启动 / 重启 Antigravity"
        }
        primaryMenuItem.isEnabled = engineURL != nil
        agyCLIMenuItem.title = agyCLIInstalled ? "启动 Antigravity CLI（代理模式）" : "Antigravity CLI 未安装"
        agyCLIMenuItem.isEnabled = agyCLIInstalled && engineURL != nil
    }

    private func updateIPInfoInterface() {
        if let info = lastIPInfo {
            ipInfoMenuItem.title = info.menuTitle
            if info.isSuccess {
                ipAddressMenuItem.title = "IP 地址: \(info.address)"
                ipLocationMenuItem.title = "位置: \(info.location)"
                ipProviderMenuItem.title = "服务商: \(info.provider)"
                ipASNMenuItem.title = "线路: \(info.asn)"
                ipNetworkTypeMenuItem.title = "网络类型: \(info.networkType)"
                ipSourceMenuItem.title = "数据来源: \(info.source)"
                ipAddressMenuItem.isHidden = false
                ipLocationMenuItem.isHidden = false
                ipProviderMenuItem.isHidden = false
                ipASNMenuItem.isHidden = false
                ipNetworkTypeMenuItem.isHidden = false
                ipSourceMenuItem.isHidden = false
                ipErrorMenuItem.isHidden = true
            } else {
                ipAddressMenuItem.title = "IP 信息获取失败"
                ipErrorMenuItem.title = "原因: \(info.error)"
                ipAddressMenuItem.isHidden = false
                ipErrorMenuItem.isHidden = false
                ipLocationMenuItem.isHidden = true
                ipProviderMenuItem.isHidden = true
                ipASNMenuItem.isHidden = true
                ipNetworkTypeMenuItem.isHidden = true
                ipSourceMenuItem.isHidden = true
            }
        } else {
            ipInfoMenuItem.title = lastProxyReady ? "IP 信息: 正在获取…" : "IP 信息: 等待代理…"
            ipAddressMenuItem.title = "IP 地址: 尚未获取"
            ipAddressMenuItem.isHidden = false
            ipLocationMenuItem.isHidden = true
            ipProviderMenuItem.isHidden = true
            ipASNMenuItem.isHidden = true
            ipNetworkTypeMenuItem.isHidden = true
            ipSourceMenuItem.isHidden = true
            ipErrorMenuItem.isHidden = true
        }

        if ipInfoProcess == nil {
            ipRefreshButton.title = "刷新 IP 信息"
            ipRefreshButton.isEnabled = true
            ipRefreshMenuItem.isEnabled = true
        } else {
            ipRefreshButton.title = "正在刷新 IP 信息…"
            ipRefreshButton.isEnabled = false
            ipRefreshMenuItem.isEnabled = true
        }
    }

    private static func makeDisabledMenuItem(title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func refreshLoginItemState() {
        let status = SMAppService.mainApp.status
        switch status {
        case .enabled:
            loginMenuItem.state = .on
            loginMenuItem.title = "登录时启动"
        case .requiresApproval:
            loginMenuItem.state = .off
            loginMenuItem.title = "登录时启动（等待系统允许）"
        default:
            loginMenuItem.state = .off
            loginMenuItem.title = "登录时启动"
        }
    }

    private func refreshStatus() {
        guard operationProcess == nil, statusProcess == nil else { return }
        guard let engineURL else {
            state = .error("代理脚本缺失")
            updateInterface()
            return
        }

        let (process, pipe) = makeEngineProcess(engineURL: engineURL, arguments: ["--status"])
        statusProcess = process
        process.terminationHandler = { [weak self] process in
            let output = Self.readOutput(from: pipe)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.statusProcess === process {
                    self.statusProcess = nil
                }
                self.handleStatusOutput(output, exitCode: process.terminationStatus)
            }
        }

        do {
            try process.run()
        } catch {
            statusProcess = nil
            state = .error("无法运行代理脚本")
            lastStatusError = error.localizedDescription
            logger.write("Failed to run status check: \(error.localizedDescription)")
            updateInterface()
        }
    }

    private func refreshIPInfoIfNeeded(force: Bool = false) {
        guard ipInfoProcess == nil, let engineURL else { return }

        if !force, let lastIPInfoAttemptAt {
            let interval = lastIPInfo?.isSuccess == true
                ? ipInfoRefreshInterval
                : ipInfoFailureRetryInterval
            guard Date().timeIntervalSince(lastIPInfoAttemptAt) >= interval else { return }
        }

        lastIPInfoAttemptAt = Date()
        let (process, pipe) = makeEngineProcess(engineURL: engineURL, arguments: ["--ip-info"])
        ipInfoProcess = process
        updateInterface()

        process.terminationHandler = { [weak self] process in
            let output = Self.readOutput(from: pipe)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.ipInfoProcess === process {
                    self.ipInfoProcess = nil
                }

                if let info = IPInfo(output: output) {
                    self.lastIPInfo = info
                    if info.isSuccess {
                        self.logger.write("IP info: \(info.address) | \(info.location) | \(info.provider) | \(info.networkType)")
                    } else {
                        self.logger.write("IP info failed: \(info.error)")
                    }
                } else {
                    let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.lastIPInfo = .failure(message.isEmpty ? "IP 信息查询未返回有效结果。" : message)
                    self.logger.write("IP info failed: \(message)")
                }

                self.updateInterface()
            }
        }

        do {
            try process.run()
        } catch {
            ipInfoProcess = nil
            lastIPInfo = .failure("无法运行 IP 信息查询：\(error.localizedDescription)")
            logger.write("Failed to run IP info check: \(error.localizedDescription)")
            updateInterface()
        }
    }

    private func handleStatusOutput(_ output: String, exitCode: Int32) {
        guard exitCode == 0, let status = RuntimeStatus(output: output) else {
            // The engine reports probe failures as STATUS_ERROR=<reason> so the
            // menu can show why instead of a generic banner, without any UI.
            let values = Self.keyValueOutput(output)
            let reported = values["STATUS_ERROR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = output.trimmingCharacters(in: .whitespacesAndNewlines)
            state = .error("状态检查失败")
            lastStatusError = reported
                ?? (raw.isEmpty ? "状态检查未返回结果（退出码 \(exitCode)）。" : raw)
            logger.write("Status check failed (\(exitCode)): \(lastStatusError ?? "unknown error")")
            updateInterface()
            return
        }

        lastStatusError = nil
        // A recovered status re-arms alerting so a later, different failure is
        // still surfaced once.
        presentedFailureReason = nil
        let proxyChanged = lastProxyURL != "正在检测…" && lastProxyURL != status.proxyURL
        if proxyChanged {
            logger.write("Proxy configuration changed: \(status.proxyURL)")
        }
        lastProxyURL = status.proxyURL
        lastProxyReady = status.proxyIsReady
        lastConfigFile = status.configFile
        agyCLIInstalled = status.agyCLIInstalled

        if proxyChanged {
            lastIPInfo = nil
            lastIPInfoAttemptAt = nil
            refreshIPInfoIfNeeded(force: true)
        } else if status.proxyIsReady {
            refreshIPInfoIfNeeded()
        }

        if autoRecoverySuppressed {
            state = .failed(Self.shortFailureSummary(lastFailureDetail ?? "上次启动失败"))
            updateInterface()
            return
        }

        if status.pid.isEmpty {
            watchedPID = nil
            watchedSince = nil
            directLaunchPIDs.removeAll()
            promptedExistingPID = nil
            if let launchStartedAt = launchObservationStartedAt {
                let now = Date()
                // One confirmation point for both failure shapes: an exit that
                // was seen (grace period plus the observation window) and a
                // launch that never produced a process at all (observation
                // window alone).
                let confirmed: Bool
                if let exitObservedAt = startupTerminationObservedAt {
                    confirmed = LaunchLifecycle.confirmsExit(
                        launchStartedAt: launchStartedAt,
                        exitObservedAt: exitObservedAt,
                        now: now,
                        observationTimeout: directLaunchObservationTimeout
                    )
                } else {
                    confirmed = now.timeIntervalSince(launchStartedAt) >= directLaunchObservationTimeout
                }
                guard confirmed else {
                    state = .checking
                    updateInterface()
                    scheduleRefresh(after: activeRefreshInterval)
                    return
                }
                let exitWasObserved = startupTerminationObservedAt != nil
                self.launchObservationStartedAt = nil
                self.startupTerminationObservedAt = nil
                if exitWasObserved {
                    recordFailure("Antigravity 在完成网络接管前退出，未能进入可用的代理会话。请确认节点和代理客户端正常，然后重新尝试启动。", announce: false)
                } else {
                    recordFailure("Antigravity 启动后 \(Int(directLaunchObservationTimeout)) 秒内未检测到官方主进程。请确认应用已安装且未被系统拦截，然后重新尝试启动。", announce: false)
                }
                return
            }
            state = .waitingForProxy(proxyReady: status.proxyIsReady)
            // Keep the reason reachable without any dialog: the poll silently
            // refreshes this, and the menu's failure detail shows it.
            lastStatusError = status.proxyError
            updateInterface()
            scheduleRefresh(after: passiveRefreshInterval)
            return
        }

        // A live main process supersedes an exit that was observed earlier: the
        // process that left was a handover, not the app.
        startupTerminationObservedAt = nil

        if status.hasProxyEnvironment && !status.mainIsBlank {
            watchedPID = nil
            watchedSince = nil
            launchObservationStartedAt = nil
            lastFailureDetail = nil
            autoRecoverySuppressed = false
            state = .managed
            updateInterface()
            scheduleRefresh(after: passiveRefreshInterval)
            return
        }

        if watchedPID != status.pid {
            watchedPID = status.pid
            watchedSince = Date()
            state = .checking
            updateInterface()
            scheduleRefresh(after: activeRefreshInterval)
            return
        }

        if let watchedSince, Date().timeIntervalSince(watchedSince) < 2 {
            scheduleRefresh(after: activeRefreshInterval)
            return
        }

        guard status.proxyIsReady else {
            recordFailure("代理 \(status.proxyURL) 不可用，未执行自动接管。请先打开代理客户端，或切换节点后点击“重新尝试启动 Antigravity”。", announce: false)
            return
        }

        if directLaunchPIDs.contains(status.pid) {
            beginOperation(arguments: ["--auto-recover"], automatic: true)
            return
        }

        // Settle on the state and let the user act. This runs on a 1-20s timer,
        // so presenting confirmSafeRestart() here meant a modal window and
        // NSApp.activate on every tick while an unproxied Antigravity stayed
        // open -- the same focus-stealing loop this task removed elsewhere.
        // The menu item becomes "安全重启 Antigravity 以应用代理" (updateInterface)
        // and primaryAction() runs the confirmation from a real click.
        state = .restartRequired
        updateInterface()
    }

    @objc private func primaryAction(_ sender: Any?) {
        if operationProcess != nil {
            stopCurrentOperation()
            return
        }
        // A restart the poll flagged is confirmed here, on a real click, rather
        // than from the timer that detected it.
        if case .restartRequired = state {
            if confirmSafeRestart() {
                beginOperation(arguments: ["--noninteractive"], automatic: false)
            }
            return
        }
        autoRecoverySuppressed = false
        lastFailureDetail = nil
        // Deliberately keep presentedFailureReason: retrying the same broken
        // setup must not re-open the same dialog. It re-arms when a check
        // succeeds or the failure reason changes.
        watchedPID = nil
        watchedSince = nil
        logger.write("Starting Antigravity retry from menu")
        beginOperation(arguments: ["--noninteractive"], automatic: false)
    }

    @objc private func launchAgyCLI(_ sender: Any?) {
        guard let commandURL = Bundle.main.resourceURL?.appendingPathComponent("AntigravityCLI.command"),
              FileManager.default.isExecutableFile(atPath: commandURL.path) else {
            showAlert(title: "Antigravity CLI 启动失败", message: "启动脚本缺失，请重新构建 Antigravity Proxy。")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Terminal", commandURL.path]
        do {
            try process.run()
            logger.write("Opened Antigravity CLI in Terminal with current proxy detection")
        } catch {
            logger.write("Failed to open Antigravity CLI terminal: \(error.localizedDescription)")
            showAlert(title: "Antigravity CLI 启动失败", message: error.localizedDescription)
        }
    }

    @objc private func checkProxy(_ sender: Any?) {
        guard operationProcess == nil else { return }
        beginOperation(arguments: ["--dry-run"], automatic: false, isProxyCheck: true)
    }

    @objc private func refreshNow(_ sender: Any?) {
        refreshStatus()
    }

    @objc private func refreshIPInfo(_ sender: Any?) {
        refreshIPInfoIfNeeded(force: true)
    }

    private func beginOperation(arguments: [String], automatic: Bool, isProxyCheck: Bool = false) {
        guard operationProcess == nil, let engineURL else { return }
        refreshTimer?.invalidate()
        refreshTimer = nil
        launchObservationStartedAt = nil
        startupTerminationObservedAt = nil
        // The takeover this operation performs is the response owed to those
        // launches; keeping them would make the next poll start it again.
        directLaunchPIDs.removeAll()

        if automatic {
            state = .autoRecovering
            logger.write("Starting automatic recovery")
        } else if isProxyCheck {
            state = .checking
            logger.write("Starting manual proxy check")
        } else {
            state = .launching
            logger.write("Starting manual Antigravity launch")
        }
        updateInterface()

        let (process, pipe) = makeEngineProcess(engineURL: engineURL, arguments: arguments)
        operationProcess = process
        updateInterface()

        process.terminationHandler = { [weak self] process in
            let output = Self.readOutput(from: pipe)
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.operationProcess === process else { return }
                self.operationProcess = nil

                let code = process.terminationStatus
                let cleanOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanOutput.isEmpty {
                    self.logger.write("Engine output (\(code)): \(cleanOutput)")
                }

                if isProxyCheck {
                    if code == 0 {
                        self.showAlert(title: "代理检查通过", message: "代理可以连接 Google，Antigravity 可以使用当前配置。")
                        self.presentedFailureReason = nil
                        self.state = .checking
                        self.scheduleRefresh(after: 0.5)
                    } else {
                        let reason = Self.menubarError(from: output)
                            ?? (cleanOutput.isEmpty ? "请检查代理端口、节点和配置文件。" : cleanOutput)
                        self.state = .error("代理检查失败")
                        self.presentFailureAlert(title: "代理检查失败", message: reason)
                    }
                } else if code == 0 {
                    if automatic {
                        self.logger.write("Automatic recovery completed")
                    }
                    self.presentedFailureReason = nil
                    self.state = .checking
                    self.refreshIPInfoIfNeeded(force: true)
                    self.scheduleRefresh(after: 1.5)
                } else {
                    let reason = Self.autoRecoverError(from: output)
                        ?? (cleanOutput.isEmpty ? "Antigravity 未能在规定时间内完成启动。" : cleanOutput)
                    if automatic {
                        self.logger.write("Automatic recovery failed with exit code \(code)")
                    }
                    self.recordFailure(reason, announce: !automatic)
                }

                self.updateInterface()
            }
        }

        do {
            try process.run()
        } catch {
            operationProcess = nil
            state = .error("无法运行代理脚本")
            logger.write("Failed to run launcher: \(error.localizedDescription)")
            updateInterface()
        }
    }

    private func stopCurrentOperation() {
        guard let process = operationProcess else { return }
        logger.write("Stopping current operation")
        operationProcess = nil
        process.terminate()
        state = .checking
        updateInterface()
        scheduleRefresh(after: 1)
    }

    /// Records a launch failure.
    ///
    /// `announce` separates the two origins of a failure. A user-initiated
    /// launch may present one dialog; automatic recovery is driven by the 1-20s
    /// status poll, so alerting there re-opened a modal dialog on every cycle and
    /// stole focus from the menu. Background failures only update the menu and
    /// the log; the failure detail stays reachable from the menu entry.
    private func recordFailure(_ reason: String, announce: Bool) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        watchedPID = nil
        watchedSince = nil
        launchObservationStartedAt = nil
        startupTerminationObservedAt = nil
        directLaunchPIDs.removeAll()
        autoRecoverySuppressed = true
        lastFailureDetail = reason
        state = .failed(Self.shortFailureSummary(reason))
        logger.write("Antigravity startup failed: \(reason)")
        updateInterface()
        guard announce else {
            logger.write("Suppressed background failure dialog: \(reason)")
            return
        }
        presentFailureAlert(title: "Antigravity 启动失败", message: reason)
    }

    /// Presents a failure dialog at most once per distinct reason.
    ///
    /// Failures reach this path from automatic recovery cycles as well as from
    /// user actions, and a persistent problem (no proxy, unsupported region)
    /// repeats the same reason. Alerting each time stacked modal dialogs that
    /// stole focus from the menu, so a reason already shown is only recorded in
    /// the log and the menu's failure detail until it changes.
    private func presentFailureAlert(title: String, message: String) {
        let reason = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AlertGate.shouldPresent(reason: reason, lastPresented: presentedFailureReason) else {
            logger.write("Suppressed repeated failure dialog: \(reason)")
            return
        }
        presentedFailureReason = reason
        showAlert(title: title, message: reason)
    }

    private static func shortFailureSummary(_ reason: String) -> String {
        let oneLine = reason
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return oneLine.count > 42 ? String(oneLine.prefix(42)) + "…" : oneLine
    }

    /// Extracts the reason the engine emitted instead of showing UI itself.
    private static func menubarError(from output: String) -> String? {
        let values = ["AUTO_RECOVER_ERROR_BEGIN", "MENUBAR_ERROR_BEGIN"]
        for beginMarker in values {
            let endMarker = beginMarker.replacingOccurrences(of: "_BEGIN", with: "_END")
            guard let beginRange = output.range(of: beginMarker),
                  let endRange = output.range(of: endMarker, range: beginRange.upperBound..<output.endIndex) else {
                continue
            }
            let reason = output[beginRange.upperBound..<endRange.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !reason.isEmpty { return reason }
        }
        return nil
    }

    private static func autoRecoverError(from output: String) -> String? {
        let beginMarker = "AUTO_RECOVER_ERROR_BEGIN"
        let endMarker = "AUTO_RECOVER_ERROR_END"
        guard let beginRange = output.range(of: beginMarker),
              let endRange = output.range(of: endMarker, range: beginRange.upperBound..<output.endIndex) else {
            return nil
        }
        let reason = output[beginRange.upperBound..<endRange.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? nil : reason
    }

    private static func keyValueOutput(_ output: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = String(parts[1])
        }
        return values
    }

    private static func makeStatusBarIcon() -> NSImage? {
        guard let appIcon = NSImage(named: "AppIcon") ?? NSApp.applicationIconImage else {
            return NSImage(
                systemSymbolName: "a.circle.fill",
                accessibilityDescription: "Antigravity Proxy"
            )
        }

        let iconSize = NSSize(width: 18, height: 18)
        let image = NSImage(size: iconSize)
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        appIcon.draw(
            in: NSRect(origin: .zero, size: iconSize),
            from: NSRect(origin: .zero, size: appIcon.size),
            operation: .sourceOver,
            fraction: 1
        )
        image.unlockFocus()
        image.isTemplate = false
        image.accessibilityDescription = "Antigravity Proxy"
        return image
    }

    private func makeEngineProcess(engineURL: URL, arguments: [String]) -> (Process, Pipe) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = engineURL
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        return (process, pipe)
    }

    private static func readOutput(from pipe: Pipe) -> String {
        guard let data = try? pipe.fileHandleForReading.readToEnd() else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @objc private func toggleLoginItem(_ sender: Any?) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                logger.write("Login item disabled")
            } else {
                try SMAppService.mainApp.register()
                logger.write("Login item enabled")
            }
        } catch {
            logger.write("Login item update failed: \(error.localizedDescription)")
            showAlert(title: "无法修改登录项", message: error.localizedDescription)
        }
        refreshLoginItemState()
    }

    @objc private func showFailureDetail(_ sender: Any?) {
        // A launch failure is more specific than a status-probe failure, so it
        // wins; a status failure is still shown when it is all we have.
        if let lastFailureDetail {
            showAlert(title: "Antigravity 启动失败", message: lastFailureDetail)
        } else if let lastStatusError {
            showAlert(title: "状态检查失败", message: lastStatusError)
        }
    }

    @objc private func openLogs(_ sender: Any?) {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AntigravityProxy", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    @objc private func openConfig(_ sender: Any?) {
        let configuredPath = (lastConfigFile as NSString).expandingTildeInPath
        let url = configuredPath.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/antigravity-proxy.conf")
            : URL(fileURLWithPath: configuredPath)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                let template = """
                # Antigravity Proxy configuration
                # Uncomment and edit the line below when automatic system proxy detection is not suitable.
                # ANTIGRAVITY_PROXY_URL='http://127.0.0.1:33210'
                # AGY_CLI_BIN='/Users/you/.local/bin/agy'
                """
                try template.write(to: url, atomically: true, encoding: .utf8)
            }
            NSWorkspace.shared.open(url)
        } catch {
            showAlert(title: "无法打开配置", message: error.localizedDescription)
        }
    }

    @objc private func quit(_ sender: Any?) {
        logger.write("Menu bar app quitting")
        NSApp.terminate(nil)
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func confirmSafeRestart() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要重启 Antigravity"
        alert.informativeText = "检测到 Antigravity 已经在运行，但没有使用当前代理。请先保存正在编辑的内容。现在重启会先请求 Antigravity 正常退出；如果应用没有退出，不会强制终止。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "保存后立即重启")
        alert.addButton(withTitle: "稍后")
        return alert.runModal() == .alertFirstButtonReturn
    }

}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.run()

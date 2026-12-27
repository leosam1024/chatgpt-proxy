import Foundation

extension ProxyModel {
    func waitForStableNetwork() async {
        while !Task.isCancelled, isNetworkSettling, let recovery = networkRecoveryTask { await recovery.value }
    }

    func startNetworkMonitoring() {
        networkChangeMonitor.start { [weak self] in self?.networkEnvironmentDidChange() }
    }

    func suspendNetworkChecksForSleep() {
        isNetworkSuspended = true
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        isNetworkSettling = false
        invalidateNetworkResults()
    }

    func resumeNetworkChecksAfterWake() {
        isNetworkSuspended = false
        networkEnvironmentDidChange()
    }

    func networkEnvironmentDidChange() {
        networkRecoveryTask?.cancel()
        isNetworkSettling = !isNetworkSuspended
        invalidateNetworkResults()
        guard !isNetworkSuspended else { return }
        let revision = networkRevision
        networkRecoveryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 2_500_000_000) }
            catch { return }
            self?.networkEnvironmentDidStabilize(revision: revision)
        }
    }

    func networkEnvironmentDidStabilize(revision: UUID) {
        guard networkRevision == revision, !isNetworkSuspended else { return }
        isNetworkSettling = false
        networkRecoveryTask = nil
        automaticServiceSchedule.requestNow()
        // Hidden monitoring keeps its website deadline; a short disconnect never adds an extra failure.
        checkServicesAutomaticallyIfDue()
    }

    private func invalidateNetworkResults() {
        networkRevision = UUID()
        needsInitialPortProbe = false
        serviceCheckTimer?.invalidate()
        serviceCheckTimer = nil
        // A path change must not cancel a manual launch or another user operation.
        if isAutomaticServiceCheck { cancelNetworkOperation() }
        if isCheckingNetwork && !isLaunching && !statusIsError { showStatus("网络已变化，上次检测结果已失效。") }
        resetServiceProbeStates()
        portResults.removeAll()
        exitIPReport = nil
        // Forget transition failures, but keep a reported outage so its first recovery still notifies.
        if proxyHealth.failures < ProxyHealth.failureThreshold { proxyHealth = ProxyHealth() }
    }
}

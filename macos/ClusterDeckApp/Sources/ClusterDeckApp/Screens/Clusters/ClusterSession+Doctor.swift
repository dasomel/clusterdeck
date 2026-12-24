import Foundation

extension ClusterSession {
    /// Only call from a user gesture.
    func openDoctor() async {
        doctorPresented = true
        doctorError = nil
        pendingFix = nil
        await diagnose()
    }

    func closeDoctor() {
        doctorPresented = false
        pendingFix = nil
    }

    func diagnose() async {
        // Core operations share the per-profile progress log, so never diagnose over a Connect / Test.
        guard let profile, !busy else { return }
        // Latest run wins: a re-diagnose after a fix must not be dropped because an older one is in flight.
        diagnoseGeneration += 1
        let mine = diagnoseGeneration
        diagnosing = true
        let target = targetSnapshot
        do {
            let report = try await api.diagnoseProfile(profile.id)
            if mine == diagnoseGeneration, target == targetSnapshot { doctorReport = report }
        } catch {
            if mine == diagnoseGeneration, target == targetSnapshot { doctorError = Self.errorText(error) }
        }
        guard mine == diagnoseGeneration else { return }
        diagnosing = false
    }

    /// A fix button was pressed: run it, or stage it behind a confirmation.
    func requestFix(_ fix: DoctorFix) async {
        guard let profile, let action = DoctorAction(rawValue: fix.action), !busy, fixing == nil else { return }
        doctorError = nil
        if let blocker = action.blocker(for: profile) {
            doctorError = blocker
            return
        }
        // Zones are approved one click at a time in the Endpoints tab; the Doctor only takes the user there.
        if action == .approveDns {
            closeDoctor()
            tab = "endpoints"
            return
        }
        if fix.confirm || action.needsConfirmation(for: profile) {
            pendingFix = PendingFix(action: action, label: fix.label, message: PendingFix.message(action, profile: profile))
            return
        }
        await runFix(action)
    }

    func confirmPendingFix() async {
        guard let pending = pendingFix else { return }
        pendingFix = nil
        await runFix(pending.action)
    }

    /// Leaves the sheet and puts the cursor where the password goes.
    private func askForPassword() {
        closeDoctor()
        wantsPasswordFocus = true
    }

    private func runFix(_ action: DoctorAction) async {
        guard let profile, !busy, fixing == nil else { return }
        switch action {
        case .bootstrap:
            askForPassword()
            return
        case .openLocalNetworkSettings:
            openSystemURL(DoctorAction.localNetworkSettingsURL)
            return
        case .connect where ConnectRoute.of(profile) == .mainWindow && sshPassword.isEmpty && bootstrapPassword.isEmpty,
             .fetchKubeconfig where needsSshPassword && sshPassword.isEmpty:
            askForPassword()
            return
        default:
            break
        }
        fixing = action
        do {
            switch action {
            case .connect:
                await connect()
            case .startVm:
                if let runtime = profile.localRuntime,
                   let provider = LocalRuntimeLifecycleProvider(rawValue: runtime.provider.rawValue) {
                    let result = try await api.startLocalRuntime(provider, runtime.instance)
                    if !result.success { doctorError = result.message }
                }
            case .generateAliases:
                try await api.generateAliases(profile.id)
            case .fetchKubeconfig:
                let password = sshPassword.isEmpty ? nil : sshPassword
                sshPassword = ""
                fetchingKubeconfig = true
                defer { fetchingKubeconfig = false }
                _ = try await tracked(profile.id) { try await api.fetchKubeconfig(profile.id, password) }
            case .rescanEndpoints:
                await discoverEndpoints()
            case .syncHosts:
                let failure = await syncHosts()
                // The conflict resolver is a sheet of the detail view: the Doctor has to get out of its way.
                if conflictGroups != nil { closeDoctor() } else { doctorError = failure }
            case .approveDns, .bootstrap, .openLocalNetworkSettings:
                break
            }
        } catch {
            doctorError = Self.errorText(error)
        }
        fixing = nil
        if doctorPresented { await diagnose() }
    }
}

import Foundation

// Wire types of `get_connect_progress` and `diagnose_profile` (ADR-0017). Never contain secrets.

enum ProgressStep: String, Codable, Sendable, Hashable { case resolve, ssh, kubeconfig, verify, dns }
enum ProgressState: String, Codable, Sendable, Hashable { case running, ok, warn, failed }

struct ProgressEvent: Codable, Sendable, Hashable, Identifiable {
    var seq: Int
    var tsMs: Int64
    var step: ProgressStep
    var state: ProgressState
    var message: String
    var id: Int { seq }
}

struct ConnectProgress: Codable, Sendable, Hashable {
    var events: [ProgressEvent]
    var next: Int
    var active: Bool
}

enum DoctorHopID: String, Codable, Sendable, Hashable { case vm, ssh, kubeconfig, api, dns }
enum DoctorStatus: String, Codable, Sendable, Hashable { case ok, warn, fail, skipped }

struct DoctorFix: Codable, Sendable, Hashable {
    /// Kept as a string so an action unknown to this build never fails the whole report (see `DoctorAction`).
    var action: String
    var label: String
    var confirm: Bool
}

struct DoctorHop: Codable, Sendable, Hashable, Identifiable {
    var hop: DoctorHopID
    var status: DoctorStatus
    var summary: String
    var detail: String?
    var fixes: [DoctorFix]
    var id: DoctorHopID { hop }
}

struct DoctorReport: Codable, Sendable, Hashable {
    var profileId: String
    var generatedAt: String
    var hops: [DoctorHop]
}

// One launch -> measure -> quit cycle of a macOS .app; prints a single JSON object.
//
//   swiftc -O -swift-version 5 startup_bench.swift -o startup_bench
//   startup_bench --app /path/to/X.app --label name [--duration 22]
//
// What is measured (all times are milliseconds from just before the launch request):
//   proc_ms     the app's process exists
//   window_ms   first on-screen, layer-0 window larger than 200x200 owned by that process.
//               NOTE: for a WebView app this is the window frame, not rendered content, so it
//               UNDER-states the time to a usable UI. settle_ms is the content-independent proxy.
//   settle_ms   first moment CPU use of the app + its helpers stays under 5% of one core for 1 s
//               (initial load/render/startup work finished)
// Memory is the sum of `ri_phys_footprint` (what Activity Monitor calls "Memory") over the app
// process AND every process whose *responsible process* is the app (WebKit WebContent / GPU /
// Networking helpers of a WKWebView app). Nothing here reads window contents (no screen-recording
// permission) and nothing is written outside stdout.

import AppKit
import Darwin
import Foundation

// MARK: - helpers

var tb = mach_timebase_info_data_t()
mach_timebase_info(&tb)
func machToNs(_ t: UInt64) -> UInt64 { t &* UInt64(tb.numer) / UInt64(tb.denom) }
func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

// `NSWorkspace.runningApplications` only refreshes while the main run loop runs, so every wait
// below pumps it (a never-firing timer keeps `run(until:)` from returning immediately).
let keepAlive = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in }
func pump(_ ms: Double) { RunLoop.current.run(until: Date(timeIntervalSinceNow: ms / 1000)) }

typealias RespFn = @convention(c) (pid_t) -> pid_t
let respFn: RespFn? = {
    guard let h = dlopen(nil, RTLD_NOW), let s = dlsym(h, "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(s, to: RespFn.self)
}()

func allPids() -> [pid_t] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [] }
    var buf = [pid_t](repeating: 0, count: Int(n) + 64)
    let got = proc_listallpids(&buf, Int32(buf.count * MemoryLayout<pid_t>.size))
    return Array(buf.prefix(Int(max(got, 0)))).filter { $0 > 0 }
}

struct Usage { var footprint: UInt64; var cpuNs: UInt64 }
func usage(_ pid: pid_t) -> Usage? {
    var ri = rusage_info_current()
    let r = withUnsafeMutablePointer(to: &ri) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0) }
    }
    guard r == 0 else { return nil }
    return Usage(footprint: ri.ri_phys_footprint, cpuNs: machToNs(ri.ri_user_time &+ ri.ri_system_time))
}

func procName(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 256)
    proc_name(pid, &buf, 255)
    return String(cString: buf)
}

/// App process + every process it is responsible for.
func family(of app: pid_t) -> [pid_t] {
    var out = [app]
    guard let respFn else { return out }
    for p in allPids() where p != app && respFn(p) == app { out.append(p) }
    return out
}

func hasWindow(_ pid: pid_t) -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
              let b = w[kCGWindowBounds as String] as? [String: Double] else { continue }
        if (b["Width"] ?? 0) > 200 && (b["Height"] ?? 0) > 200 { return true }
    }
    return false
}

func arg(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(2)
}

// MARK: - run

guard let appPath = arg("--app") else { fail("usage: --app PATH --label NAME [--duration SECONDS]") }
let label = arg("--label") ?? "app"
let duration = Double(arg("--duration") ?? "22") ?? 22
let url = URL(fileURLWithPath: appPath).resolvingSymlinksInPath()
let resolved = url.path

// Refuse to measure on top of a running instance of the same bundle.
if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.resolvingSymlinksInPath().path == resolved }) {
    fail("an instance of \(resolved) is already running")
}

func findApp() -> NSRunningApplication? {
    NSWorkspace.shared.runningApplications.first { $0.bundleURL?.resolvingSymlinksInPath().path == resolved }
}

let t0 = nowNs()
let cfg = NSWorkspace.OpenConfiguration()
cfg.createsNewApplicationInstance = true
cfg.activates = true
let sem = DispatchSemaphore(value: 0)
var launchError: String?
NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
    if let err { launchError = String(describing: err) }
    sem.signal()
}
let waitUntil = nowNs() + UInt64(20e9)
while nowNs() < waitUntil, sem.wait(timeout: .now()) == .timedOut { pump(10) }
if let launchError { fail("launch failed: \(launchError)") }

var appPid: pid_t = 0
var procMs: Double?
var windowMs: Double?
while nowNs() - t0 < UInt64(30e9) {
    if let a = findApp() { appPid = a.processIdentifier; procMs = Double(nowNs() - t0) / 1e6; break }
    pump(10)
}
guard appPid != 0 else { fail("process never appeared") }

struct Sample { var t: Double; var footprint: UInt64; var main: UInt64; var web: UInt64; var other: UInt64; var cpuNs: UInt64; var helpers: Int; var webkit: Int }
var samples: [Sample] = []
var settleMs: Double?
var belowSince: Double?
var lastCpu: UInt64 = 0
var cpuByPid: [Int32: UInt64] = [:]
var lastT: Double = 0
var peak: UInt64 = 0
var helperNames = Set<String>()

while true {
    let t = Double(nowNs() - t0) / 1e6
    if windowMs == nil, hasWindow(appPid) { windowMs = t }
    let fam = family(of: appPid)
    var fp: UInt64 = 0, cpu: UInt64 = 0, webCount = 0, fMain: UInt64 = 0, fWeb: UInt64 = 0, fOther: UInt64 = 0
    for p in fam {
        guard let u = usage(p) else { continue }
        fp &+= u.footprint
        // Keep each pid's highest CPU time seen, so a child that exits does not subtract its CPU from the total.
        cpuByPid[p] = max(cpuByPid[p] ?? 0, u.cpuNs)
        if p == appPid { fMain &+= u.footprint }
        else {
            let n = procName(p)
            helperNames.insert(n)
            // WebView helpers (WebContent / GPU / Networking) vs short-lived CLI children the core runs.
            if n.hasPrefix("com.apple.WebKit") || n.contains("WebKit") { fWeb &+= u.footprint; webCount += 1 } else { fOther &+= u.footprint }
        }
    }
    cpu = cpuByPid.values.reduce(0, &+)
    peak = max(peak, fp)
    samples.append(Sample(t: t, footprint: fp, main: fMain, web: fWeb, other: fOther, cpuNs: cpu, helpers: fam.count - 1, webkit: webCount))
    // CPU% of one core over the last >=1 s window.
    if settleMs == nil {
        if t - lastT >= 250 {
            let dCpu = Double(cpu &- lastCpu), dT = (t - lastT) * 1e6
            let pct = lastT == 0 && lastCpu == 0 ? 100 : dCpu / dT * 100
            if pct < 5 {
                if belowSince == nil { belowSince = lastT }
                if t - (belowSince ?? t) >= 1000 { settleMs = belowSince }
            } else { belowSince = nil }
            lastCpu = cpu; lastT = t
        }
    }
    if t >= duration * 1000 { break }
    pump(100)
}

func nearest(_ sec: Double) -> Sample? { samples.min { abs($0.t - sec * 1000) < abs($1.t - sec * 1000) ? true : false } }
func mb(_ b: UInt64) -> Double { (Double(b) / 1_048_576 * 10).rounded() / 10 }

let at10 = nearest(10)
var idleCpuPct: Double?
if let a = samples.first(where: { $0.t >= 10_000 }), let b = samples.last, b.t > a.t {
    idleCpuPct = ((Double(b.cpuNs &- a.cpuNs) / ((b.t - a.t) * 1e6)) * 100 * 100).rounded() / 100
}
let helperCount = samples.map(\.helpers).max() ?? 0
let webkitCount = samples.map(\.webkit).max() ?? 0
let tl: [String: Double] = Dictionary(uniqueKeysWithValues: [2.0, 5.0, 10.0, 15.0, 20.0].compactMap { s in
    nearest(s).map { ("mb_at_\(Int(s))s", mb($0.footprint)) }
})

// Quit through the normal terminate path (applicationShouldTerminate / RunEvent::Exit).
let q0 = nowNs()
var forced = false
findApp()?.terminate()
while nowNs() - q0 < UInt64(15e9) {
    if findApp() == nil { break }
    pump(20)
}
if let a = findApp() { forced = true; a.forceTerminate(); pump(500) }
let quitMs = Double(nowNs() - q0) / 1e6

var out: [String: Any] = [
    "label": label,
    "proc_ms": (procMs ?? -1).rounded(),
    "window_ms": windowMs.map { $0.rounded() } as Any? ?? NSNull(),
    "settle_ms": settleMs.map { $0.rounded() } as Any? ?? NSNull(),
    "mb_at_10s": at10.map { mb($0.footprint) } as Any? ?? NSNull(),
    "mb_main_at_10s": at10.map { mb($0.main) } as Any? ?? NSNull(),
    "mb_webkit_at_10s": at10.map { mb($0.web) } as Any? ?? NSNull(),
    "mb_other_children_at_10s": at10.map { mb($0.other) } as Any? ?? NSNull(),
    "mb_main_peak": mb(samples.map(\.main).max() ?? 0),
    "mb_webkit_peak": mb(samples.map(\.web).max() ?? 0),
    "mb_peak": mb(peak),
    "idle_cpu_pct_10_to_end": idleCpuPct as Any? ?? NSNull(),
    "helper_processes": helperCount,   // all child processes incl. short-lived CLI probes
    "webkit_helper_processes": webkitCount,
    "helper_names": helperNames.sorted(),
    "quit_ms": quitMs.rounded(),
    "quit_forced": forced,
    "responsibility_api": respFn != nil,
]
for (k, v) in tl { out[k] = v }
let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
print(String(data: data, encoding: .utf8)!)

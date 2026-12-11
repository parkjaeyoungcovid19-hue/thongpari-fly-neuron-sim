#if DIAGNOSTICS
// --externaliotest, V8.5 part: clock negotiation. Deterministic runs admit lockstep peers only; wall_clock peers
// are interactive-only and keep the peer's source time apart from the host's receive time.
// Refusals are checked as "rejected with code AND the stored state digest is unchanged". Wall-clock expiry is
// driven by an injected host clock while the REAL sim advances, so it is proven to follow host time, not sim ticks.
import Foundation

private final class HostClockBox { var now = 1000.0 }

func runExternalIOClockChecks(_ suite: Suite, fixture: (String) -> Any?) {
    func check(_ name: String, _ ok: Bool, _ detail: String = "") { suite.check("V8.5 " + name, ok, detail) }
    guard let envJSON = fixture("descriptor-external-environment.json") as? [String: Any],
          let auxJSON = fixture("descriptor-auxiliary.json") as? [String: Any],
          let obsBase = fixture("observation-loopback.json") as? [String: Any] else { check("fixtures available", false); return }
    guard let conn = loadConnectome(), let sim0 = makeDiagSim(connectome: conn) else { check("connectome + sim available", false); return }
    let n = sim0.n, fm = FileManager.default
    let E = "fixture.loopback", LA = "fixture.lock_sensor", WA = "fixture.wall_sensor", WE = "fixture.wall_env", WN = "fixture.wall_quiet", WI = "fixture.wall_inject"

    func channel(_ id: String, unit: String, min: Double, max: Double, optional: Bool = true) -> [String: Any] {
        ["channel_id": id, "kind": "continuous", "unit": unit, "axis": "none", "min": min, "max": max, "length": 1, "rate_hz": 30, "optional": optional]
    }
    func sensor(_ id: String, clock: String) -> [String: Any] {   // auxiliary with one mapped, required channel
        var d = auxJSON
        d["module_id"] = id; d["clock_mode"] = clock
        d["observations"] = [channel("loom_left", unit: "normalized", min: 0, max: 1, optional: false)]
        d["capabilities"] = clock == "lockstep" ? ["observation_frames", "lockstep_clock"] : ["observation_frames"]
        d["required_capabilities"] = ["observation_frames"]
        return d
    }
    var wallEnv = envJSON; wallEnv["module_id"] = WE; wallEnv["clock_mode"] = "wall_clock"
    wallEnv["capabilities"] = (envJSON["capabilities"] as! [String]).filter { $0 != "lockstep_clock" }
    var quiet = sensor(WN, clock: "wall_clock"); quiet["observations"] = []     // wall_clock but can influence nothing
    var inject = sensor(WI, clock: "wall_clock")
    inject["capabilities"] = ["observation_frames", "raw_neural_injection"]
    inject["observations"] = (inject["observations"] as! [Any]) + [channel("inject_neuron", unit: "count", min: 0, max: Double(2 * n)), channel("inject_strength", unit: "none", min: 0, max: 1)]
    let all = [envJSON, sensor(LA, clock: "lockstep"), sensor(WA, clock: "wall_clock"), wallEnv, quiet, inject]

    var dirs: [URL] = []
    defer { for d in dirs { try? fm.removeItem(at: d) } }
    func session(_ descriptors: [[String: Any]]) -> ExternalIOSession {
        let dir = fm.temporaryDirectory.appendingPathComponent("externalio-clock-\(getpid())-\(dirs.count)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        for (i, d) in descriptors.enumerated() { try? JSONSerialization.data(withJSONObject: d).write(to: dir.appendingPathComponent("m\(i).json")) }
        return ExternalIOSession(registry: ExternalIOModuleRegistry(directories: [dir]))
    }
    func sessionCode(_ op: () throws -> Void) -> String? {
        do { try op(); return nil } catch let e as ExternalIOSessionError { return e.code.rawValue } catch { return "other" }
    }
    func pathCode(_ r: Result<Void, ExternalIOPathError>) -> String? { if case .failure(let e) = r { return e.code.rawValue }; return nil }
    func digest(_ s: ExternalIOSession, _ ids: [String]) -> String {
        "\(s.runMode) \(s.owner.label) \(s.failure ?? "-") " + ids.map { "\($0):\(s.lifecycle($0)?.rawValue ?? "?")" }.joined(separator: ",")
    }

    // ---- A. session level: who may enter / attach in which run mode ---------------------------------------------------------
    let all6 = [E, LA, WA, WE, WN, WI]
    let s1 = session(all)
    check("a fresh session is an interactive run", s1.runMode == .interactive && s1.clockStatus() == ExternalIOClockStatus(runMode: .interactive, wallClockPeers: []))
    try? s1.attach(WA); try? s1.attach(E); try? s1.acquireOutput(E)
    let d1 = digest(s1, all6)
    check("deterministic start with a wall_clock peer attached is refused (clock_mismatch) and nothing changes",
          sessionCode({ try s1.enterRunMode(.deterministic) }) == "clock_mismatch" && digest(s1, all6) == d1 && s1.runMode == .interactive
            && s1.clockStatus().wallClockPeers == [WA] && !s1.clockStatus().deterministicAllowed && s1.owner == .module(E), digest(s1, all6))
    check("interactive accepts a wall_clock peer next to a lockstep one: both attach, the lockstep module keeps body output",
          s1.lifecycle(WA) == .attached && s1.lifecycle(E) == .attached && s1.owner == .module(E))
    try? s1.detach(WA)
    check("once the wall_clock peer is detached, deterministic start is allowed (lockstep peers only)",
          sessionCode({ try s1.enterRunMode(.deterministic) }) == nil && s1.runMode == .deterministic && s1.clockStatus().deterministicAllowed)
    let d1b = digest(s1, all6)
    check("attaching a wall_clock peer during a deterministic run is refused (clock_mismatch): stays validated, nothing changes",
          sessionCode({ try s1.attach(WE) }) == "clock_mismatch" && sessionCode({ try s1.attach(WI) }) == "clock_mismatch"
            && sessionCode({ try s1.transition(WI, to: .attached) }) == "clock_mismatch"
            && [WE, WI].allSatisfy { s1.lifecycle($0) == .validated } && digest(s1, all6) == d1b && s1.owner == .module(E))
    check("a lockstep peer and a wall_clock module that can influence nothing still attach during a deterministic run",
          sessionCode({ try s1.attach(LA) }) == nil && sessionCode({ try s1.attach(WN) }) == nil && s1.runMode == .deterministic)
    let s1b = session(all)   // (a detached module cannot be re-attached: use a fresh session for the interactive return)
    try? s1b.attach(LA); try? s1b.enterRunMode(.deterministic)
    check("back to an interactive run: the wall_clock peer now attaches",
          sessionCode({ try s1b.attach(WA) }) == "clock_mismatch" && sessionCode({ try s1b.enterRunMode(.interactive) }) == nil
            && sessionCode({ try s1b.attach(WA) }) == nil && s1b.runMode == .interactive)
    check("with it attached again, entering deterministic is refused again and the run stays interactive",
          sessionCode({ try s1b.enterRunMode(.deterministic) }) == "clock_mismatch" && s1b.runMode == .interactive)

    let s2 = session(all)   // a wall_clock external_environment owner blocks deterministic until it is gone
    try? s2.attach(WE); try? s2.acquireOutput(WE)
    check("a wall_clock module that owns body output blocks a deterministic start",
          sessionCode({ try s2.enterRunMode(.deterministic) }) == "clock_mismatch" && s2.runMode == .interactive && s2.owner == .module(WE))
    try? s2.detach(WE)
    check("after it is released and detached the deterministic start is allowed", sessionCode({ try s2.enterRunMode(.deterministic) }) == nil && s2.owner == .defaultWorld)

    let s3 = session(all)   // no module at all
    check("no module attached: deterministic start allowed, and the model/line say so",
          { let m = ExternalIOModuleListModel(s3.registry, session: s3)
            return m.runClock == "interactive" && m.deterministicBlockedBy.isEmpty && ExternalModulesText.clockLine(m).contains("allowed") }()
            && sessionCode({ try s3.enterRunMode(.deterministic) }) == nil
            && ExternalIOModuleListModel(s3.registry, session: s3).runClock == "deterministic")
    let empty = ExternalIOModuleListModel(session([]).registry)
    check("an empty registry shows no clock line (no-module World page text is unchanged)",
          empty.modules.isEmpty && !ExternalModulesText.lines(empty).contains("Clock:") && !ExternalModulesText.lines(empty).contains("시계:"))
    let m1 = ExternalIOModuleListModel(s1b.registry, session: s1b), wa = m1.modules.first { $0.moduleID == WA }
    check("status value: run clock interactive, per-module clock_mode, and the blocking wall_clock peer are exposed and rendered",
          m1.runClock == "interactive" && m1.deterministicBlockedBy == [WA] && wa?.clockMode == "wall_clock"
            && m1.modules.first { $0.moduleID == LA }?.clockMode == "lockstep"
            && ExternalModulesText.clockLine(m1).contains(WA) && ExternalModulesText.lines(m1).contains(WA))
    if let src = try? String(contentsOf: URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("Sources/App/Coordinator+Session.swift"), encoding: .utf8),
       let start = src.range(of: "func startDeterministicSession()"), let gate = src.range(of: "externalIO.enterRunMode(.deterministic)", range: start.upperBound..<src.endIndex),
       let mutate = src.range(of: "deterministicEnabled = true", range: start.upperBound..<src.endIndex) {
        check("Coordinator asks the session before it changes any state when a deterministic session starts, and the interactive begin enters interactive",
              gate.lowerBound < mutate.lowerBound && src.contains("externalIO.enterRunMode(.interactive)"))
    } else { check("Coordinator+Session.swift gate present", false) }

    // ---- B. interactive wall_clock frames ----------------------------------------------------------------------------------
    struct Rig { let coord: Coordinator; let sim: MetalSim; let session: ExternalIOSession; let host: HostClockBox }
    var keep: [Coordinator] = []
    func rig(_ attach: [String], epoch: Int = 1, deterministic: Bool = false) -> Rig {
        let s = session(all)
        if deterministic { try? s.enterRunMode(.deterministic) }
        let sim = makeDiagSim(connectome: conn)!
        let coord = Coordinator(bounds: CGSize(width: 800, height: 600), sim: sim, externalIO: s)
        keep.append(coord)
        let host = HostClockBox()
        coord.externalNeural.hostClock = { host.now }
        for id in attach { try? s.attach(id); _ = try? coord.externalNeural.bind(id, sessionID: "fixture-session", epoch: epoch) }
        return Rig(coord: coord, sim: sim, session: s, host: host)
    }
    func frame(_ id: String, seq: Int, source: Int, validity: Int, epoch: Int = 1, session: String = "fixture-session", wall: Bool = true,
               _ channels: [(String, Double)] = [("loom_left", 0.8)]) -> Data {
        var base = obsBase; base["module_id"] = id; base["receive_monotonic_time"] = 9999   // a peer-stamped receive time must be ignored
        return obsData(base, seq: seq, tick: source, until: source + validity, epoch: epoch, session: session, timebase: wall ? "wall_clock" : "sim_tick", channels)
    }
    func sensoryRecords(_ r: Rig, _ id: String) -> [ExternalIOTraceRecord] { r.coord.externalNeural.trace(id).filter { $0.kind == .sensory } }

    let w = rig([WA])
    _ = w.coord.advanceExternalIOQuantumForTesting(ticks: 100)
    let peerSource = 5_000_000, receiveAt = w.host.now
    check("wall_clock module binds in an interactive run and its channel maps to the existing input",
          w.coord.externalNeural.report(WA)?.sensory.keys.sorted() == ["loom_left"] && w.session.runMode == .interactive)
    let ctl = rig([LA])   // same numbers as a lockstep frame: the peer's source time would be a future sim tick
    _ = ctl.coord.advanceExternalIOQuantumForTesting(ticks: 100)
    check("control: the same source_tick on a lockstep (sim_tick) module is a future tick and is refused (future_tick)",
          pathCode(ctl.coord.externalNeural.submit(frame(LA, seq: 1, source: peerSource, validity: 50, wall: false), moduleID: LA, receiveMonotonic: receiveAt, now: ctl.sim.simMs, neuronCount: n)) == "future_tick")
    let first = frame(WA, seq: 1, source: peerSource, validity: 50)
    check("a wall_clock frame whose source time is far beyond the sim clock is accepted: source time is not a sim tick",
          pathCode(w.coord.externalNeural.submit(first, moduleID: WA, receiveMonotonic: receiveAt, now: w.sim.simMs, neuronCount: n)) == nil)
    let expiry = receiveAt + Double(50) / 1000
    check("host expiry = host receive time + declared validity (peer clock only contributes the span)",
          w.coord.externalNeural.status(WA)?.activeHostExpiry == expiry && w.coord.externalNeural.status(WA)?.activeSeq == 1)
    let simBeforeApply = w.sim.simMs
    _ = w.coord.advanceExternalIOQuantumForTesting(ticks: 20)
    let rec1 = sensoryRecords(w, WA).first
    check("applied at the host's next tick after receipt; source time and host receive time are recorded separately",
          rec1?.tick == simBeforeApply + 1 && rec1?.clock?.sourceTime == peerSource && rec1?.clock?.receiveMonotonic == receiveAt
            && rec1?.clock?.hostExpiry == expiry && rec1?.frameSeq == 1 && Double(rec1?.tick ?? -1) != rec1?.clock?.receiveMonotonic && rec1?.tick != rec1?.clock?.sourceTime,
          "\(String(describing: rec1))")
    check("the frame drives the existing loom input", w.sim.loomL == 0.8 && w.sim.loomR == 0)
    let held = digest(w.session, [WA])
    for _ in 0..<10 { _ = w.coord.advanceExternalIOQuantumForTesting(ticks: 20) }   // 200 sim ticks, host clock unmoved
    check("expiry follows HOST time, not sim ticks: 200 sim ticks later (4x the 50 ms validity) with an unmoved host clock the input still holds",
          w.sim.loomL == 0.8 && w.coord.externalNeural.status(WA)?.activeSeq == 1 && digest(w.session, [WA]) == held)
    w.host.now = expiry   // inclusive boundary
    _ = w.coord.advanceExternalIOQuantumForTesting(ticks: 20)
    check("at exactly the host expiry the input still holds (inclusive)", w.sim.loomL == 0.8)
    w.host.now = expiry.nextUp
    _ = w.coord.advanceExternalIOQuantumForTesting(ticks: 20)
    check("one ulp past the host expiry the input is dropped at the next tick", w.sim.loomL == 0 && w.coord.externalNeural.status(WA)?.activeSeq == nil)

    // refusals: wall timebase, stored state digest unchanged
    w.host.now = receiveAt + 10
    let ok2 = frame(WA, seq: 2, source: peerSource + 1000, validity: 50)
    check("a later frame is accepted and applied at a later sim tick than the first",
          pathCode(w.coord.externalNeural.submit(ok2, moduleID: WA, receiveMonotonic: w.host.now, now: w.sim.simMs, neuronCount: n)) == nil)
    _ = w.coord.advanceExternalIOQuantumForTesting(ticks: 20)
    let rec2 = sensoryRecords(w, WA).last
    check("...with its own source/receive times", rec2?.frameSeq == 2 && (rec2?.tick ?? 0) > (rec1?.tick ?? Int.max) && rec2?.clock?.sourceTime == peerSource + 1000 && rec2?.clock?.receiveMonotonic == receiveAt + 10)
    let before = w.coord.externalNeural.status(WA), reqs = w.sim.directStimulationStatus().requests
    func refused(_ name: String, _ data: Data, _ want: String, receive: Double? = nil) {
        let got = pathCode(w.coord.externalNeural.submit(data, moduleID: WA, receiveMonotonic: receive ?? w.host.now, now: w.sim.simMs, neuronCount: n))
        check("refused \(name): \(want), stored state unchanged", got == want && w.coord.externalNeural.status(WA) == before && w.sim.directStimulationStatus().requests == reqs, "got \(got ?? "accepted")")
    }
    refused("stale seq", frame(WA, seq: 2, source: peerSource + 2000, validity: 50), "stale_seq")
    refused("old seq", frame(WA, seq: 1, source: peerSource + 2000, validity: 50), "stale_seq")
    refused("other session", frame(WA, seq: 3, source: peerSource + 2000, validity: 50, session: "someone-else"), "wrong_session")
    refused("host-expired frame (receive time + validity already past the host clock)", frame(WA, seq: 3, source: peerSource + 2000, validity: 5), "expired", receive: w.host.now - 1)
    refused("zero-validity frame by the time the host clock moved on", frame(WA, seq: 3, source: peerSource + 2000, validity: 0), "expired", receive: w.host.now - 0.001)
    refused("sim_tick timebase from a wall_clock module", frame(WA, seq: 3, source: 10, validity: 50, wall: false), "unsupported_timebase")
    refused("out-of-range content", frame(WA, seq: 3, source: peerSource + 2000, validity: 50, [("loom_left", 1.5)]), "invalid_frame")
    let ep = rig([WA], epoch: 2)
    let epBefore = ep.coord.externalNeural.status(WA)
    check("old epoch refused (stale_epoch) and future epoch refused (unknown_epoch) for wall_clock frames too, nothing stored",
          pathCode(ep.coord.externalNeural.submit(frame(WA, seq: 1, source: 1, validity: 50, epoch: 1), moduleID: WA, receiveMonotonic: ep.host.now, now: 0, neuronCount: n)) == "stale_epoch"
            && pathCode(ep.coord.externalNeural.submit(frame(WA, seq: 1, source: 1, validity: 50, epoch: 3), moduleID: WA, receiveMonotonic: ep.host.now, now: 0, neuronCount: n)) == "unknown_epoch"
            && ep.coord.externalNeural.status(WA) == epBefore)
    let lw = rig([LA])
    check("a lockstep module still cannot send wall_clock timebase frames (rejected at decode)",
          pathCode(lw.coord.externalNeural.submit(frame(LA, seq: 1, source: 0, validity: 50), moduleID: LA, receiveMonotonic: 1, now: 0, neuronCount: n)) == "invalid_frame")
    let wi = rig([WI])
    check("raw neural injection is not offered to a wall_clock module (sim-tick timed): bind refuses the channels, a frame using them is refused, no stimulation",
          wi.coord.externalNeural.report(WI)?.injection == false && wi.coord.externalNeural.report(WI)?.refused["inject_neuron"] == .unsupportedTimebase
            && pathCode(wi.coord.externalNeural.submit(frame(WI, seq: 1, source: 1, validity: 50, [("loom_left", 0), ("inject_neuron", 5), ("inject_strength", 1)]), moduleID: WI, receiveMonotonic: wi.host.now, now: 0, neuronCount: n)) == "unsupported_timebase"
            && wi.sim.directStimulationStatus().requests == 0)

    // same input, two clocks: a wall frame equals an equally long lockstep frame in what it does to the brain
    func drive(_ id: String, wall: Bool) -> [Float] {
        let r = rig([id])
        _ = r.coord.advanceExternalIOQuantumForTesting(ticks: 20)
        _ = r.coord.externalNeural.submit(frame(id, seq: 1, source: wall ? peerSource : r.sim.simMs, validity: 1000, wall: wall), moduleID: id, receiveMonotonic: r.host.now, now: r.sim.simMs, neuronCount: n)
        for _ in 0..<5 { _ = r.coord.advanceExternalIOQuantumForTesting(ticks: 20) }
        return r.sim.membrane()
    }
    let wallM = drive(WA, wall: true), lockM = drive(LA, wall: false)
    check("a wall_clock frame drives the brain exactly like the same lockstep frame (same adapter, same membrane state)", wallM == lockM && !wallM.isEmpty)

    // ---- C. lockstep behaviour is the same in either run class ---------------------------------------------------------------
    func lockstepRun(deterministic: Bool) -> (membrane: [Float], trace: [ExternalIOTraceRecord], frames: Int) {
        let r = rig([E], deterministic: deterministic)
        let ep = ExternalIOLoopbackEndpoint()
        r.coord.externalNeural.setEndpoint(E, ep.receive); try? r.session.acquireOutput(E)
        for q in 0..<30 {
            if q >= 5, q < 15 { _ = r.coord.externalNeural.submit(frame(E, seq: q - 4, source: r.sim.simMs, validity: 40, wall: false), moduleID: E, receiveMonotonic: Double(q), now: r.sim.simMs, neuronCount: n) }
            _ = r.coord.advanceExternalIOQuantumForTesting(ticks: 20)
        }
        return (r.sim.membrane(), r.coord.externalNeural.trace(E), ep.received.count)
    }
    let inter = lockstepRun(deterministic: false), det = lockstepRun(deterministic: true)
    check("lockstep peer: an interactive run and a deterministic run are identical (membrane, trace, action frames)",
          inter.membrane == det.membrane && inter.trace == det.trace && inter.frames == det.frames && inter.frames > 5 && !inter.trace.isEmpty)
    check("lockstep frames carry no wall-clock stamp (V8.4 records are unchanged)", inter.trace.allSatisfy { $0.clock == nil })
}
#endif

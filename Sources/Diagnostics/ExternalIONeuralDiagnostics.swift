#if DIAGNOSTICS
// --externaliotest, V8.4 part: the round trip fixture observation -> sensory adapter -> the REAL
// MetalSim (via Coordinator.advanceNeuralQuantum) -> SignalBuilder -> ActionFrame -> fixture endpoint.
//
// Proof that the path is neural and not host echo: the same observation sequence is run against a
// connected sim and an unconnected control with the same pinned seed (`--seed`, else the diagnostics
// seed). Expected directions come from the documented sim behaviour (CLAUDE.md: a left loom drives
// LC4/LPLC2, `nervous` up, turnBias negative, GF escape; rest is silent), never from adapter constants.
// Refusals are checked as "rejected with code AND nothing stored/applied".
import Foundation

let obsUnits = ["inject_neuron": "count", "inject_strength": "none", "heading": "deg"]

func obsData(_ base: [String: Any], seq: Int, tick: Int, until: Int, epoch: Int = 1, session: String = "fixture-session",
                     timebase: String? = nil, _ channels: [(String, Double)]) -> Data {
    var o = base
    o["seq"] = seq; o["source_tick"] = tick; o["valid_until"] = until; o["epoch"] = epoch; o["session_id"] = session
    if let timebase { o["timebase"] = timebase }
    o["channels"] = channels.map { ["channel_id": $0.0, "unit": obsUnits[$0.0] ?? "normalized", "values": [$0.1]] as [String: Any] }
    return (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
}

func runExternalIONeuralChecks(_ suite: Suite, fixture: (String) -> Any?) {
    func check(_ name: String, _ ok: Bool, _ detail: String = "") { suite.check("V8.4 " + name, ok, detail) }
    guard let envJSON = fixture("descriptor-external-environment.json") as? [String: Any],
          let auxJSON = fixture("descriptor-auxiliary.json") as? [String: Any],
          let obsBase = fixture("observation-loopback.json") as? [String: Any] else { check("fixtures available", false); return }
    guard let conn = loadConnectome(), let sim0 = makeDiagSim(connectome: conn) else { check("connectome + sim available", false); return }
    let E = "fixture.loopback", A = "fixture.sensor_loopback", n = sim0.n
    let fm = FileManager.default

    // ---- helpers ---------------------------------------------------------------------------------------
    var dirs: [URL] = []
    defer { for d in dirs { try? fm.removeItem(at: d) } }
    func session(_ descriptors: [[String: Any]]) -> ExternalIOSession {
        let dir = fm.temporaryDirectory.appendingPathComponent("externalio-neural-\(getpid())-\(dirs.count)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        for (i, d) in descriptors.enumerated() { try? JSONSerialization.data(withJSONObject: d).write(to: dir.appendingPathComponent("m\(i).json")) }
        return ExternalIOSession(registry: ExternalIOModuleRegistry(directories: [dir]))
    }
    func channel(_ id: String, unit: String, min: Double, max: Double, optional: Bool = true) -> [String: Any] {
        ["channel_id": id, "kind": "continuous", "unit": unit, "axis": "none", "min": min, "max": max, "length": 1, "rate_hz": 30, "optional": optional]
    }
    func rawEnv(capable: Bool) -> [String: Any] {
        var d = envJSON
        if capable { d["capabilities"] = (d["capabilities"] as! [String]) + ["raw_neural_injection"] }
        d["observations"] = (d["observations"] as! [Any]) + [channel("inject_neuron", unit: "count", min: 0, max: Double(2 * n)),   // wider than the sim: the host bound must hold, not the descriptor
                                                              channel("inject_strength", unit: "none", min: 0, max: 1)]
        return d
    }
    var coordinators: [Coordinator] = []   // keep alive; simulations are independent, same seed
    func rig(_ descriptors: [[String: Any]], attach: [String] = [], owner: String? = nil, bind: Bool = true)
        -> (coord: Coordinator, sim: MetalSim, session: ExternalIOSession, endpoint: ExternalIOLoopbackEndpoint) {
        let s = session(descriptors)
        let sim = makeDiagSim(connectome: conn)!
        let coord = Coordinator(bounds: CGSize(width: 800, height: 600), sim: sim, externalIO: s)
        coordinators.append(coord)
        let ep = ExternalIOLoopbackEndpoint()
        for id in attach {
            try? s.attach(id)
            if bind { _ = try? coord.externalNeural.bind(id, sessionID: "fixture-session", epoch: 1); coord.externalNeural.setEndpoint(id, ep.receive) }
        }
        if let owner { try? s.acquireOutput(owner) }
        return (coord, sim, s, ep)
    }
    func code(_ r: Result<Void, ExternalIOPathError>) -> String? { if case .failure(let e) = r { return e.code.rawValue }; return nil }

    // ---- bind: what is connected, what is refused ---------------------------------------------------------
    let b = rig([envJSON, auxJSON], attach: [E])
    let rep = b.coord.externalNeural.report(E)
    check("bind connects exactly the channels that have an existing sensory input",
          Set(rep?.sensory.keys.map { $0 } ?? []) == ["loom_left", "loom_right", "air_puff", "touch"], "\(String(describing: rep?.sensory.keys.sorted()))")
    check("a declared channel with no existing input (heading) is refused, not guessed: unmapped_channel", rep?.refused == ["heading": .unmappedChannel], "\(String(describing: rep?.refused))")
    check("neural-named action channels are served; the game-style `move`/`mode_switch` are never filled",
          Set(rep?.served ?? []) == ["nervous", "turn_bias", "walk_drive", "wing_drive", "arousal", "escape"]
            && rep?.unserved["move"] == .unmappedChannel && rep?.unserved["mode_switch"] == .unmappedChannel, "\(String(describing: rep))")
    let auxBind = rig([envJSON, auxJSON], attach: [A], bind: false)
    check("bind refuses a module whose REQUIRED observation channel has no existing input (intensity)",
          { do { _ = try auxBind.coord.externalNeural.bind(A, sessionID: "fixture-session", epoch: 1); return false }
            catch let e as ExternalIOPathError { return e.code == .unmappedChannel } catch { return false } }() && auxBind.coord.externalNeural.status(A) == nil)
    var narrow = envJSON   // declared range does not contain the decoder's range -> that action channel is not served
    narrow["actions"] = (envJSON["actions"] as! [[String: Any]]).map { a in
        var a = a; if a["channel_id"] as? String == "walk_drive" { a["max"] = 1.0 }; return a }
    check("an action channel whose declared range is narrower than the decoder's is refused (incompatible_channel)",
          rig([narrow], attach: [E]).coord.externalNeural.report(E)?.unserved["walk_drive"] == .incompatibleChannel)
    let bodySide = envJSON["actions"] as! [[String: Any]]
    var withTempo = envJSON; withTempo["actions"] = bodySide + [["channel_id": "tempo", "kind": "continuous", "unit": "normalized", "axis": "none", "min": 0.2, "max": 2.0, "length": 1, "rate_hz": 30]]
    check("body-side fields (tempo/sleep) are not neural output and are never served",
          rig([withTempo], attach: [E]).coord.externalNeural.report(E)?.unserved["tempo"] == .unmappedChannel)

    // ---- the decoder table: every served field reads the real BrainSignals value -------------------------------
    var probe = BrainSignals()
    probe.escape = true; probe.nervous = 0.11; probe.turnBias = -0.22; probe.backward = true; probe.walkDrive = 0.33
    probe.groomDrive = 0.44; probe.wingDrive = 0.55; probe.arousal = 0.66
    let mirror = Dictionary(uniqueKeysWithValues: Mirror(reflecting: probe).children.compactMap { c in c.label.map { ($0, c.value) } })
    check("decoder reads each non-body-side BrainSignals field (compared with a Mirror of the struct)",
          ExternalIONeuralDecoder.servable.allSatisfy { f in
              let m = mirror[f.name]
              let want = (m as? Bool).map { $0 ? 1.0 : 0.0 } ?? (m as? CGFloat).map { Double($0) }
              return want != nil && ExternalIONeuralDecoder.value(f.name, probe) == want
          } && ExternalIONeuralDecoder.servable.count == 8 && ExternalIONeuralDecoder.value("tempo", probe) == nil)

    // ---- the round trip: connected vs unconnected control, same seed ---------------------------------------------
    let quantum = 20, warm = 5, driven = 20, after = 15
    struct Row { var tick: Int; var rateLoom: Float; var signals: BrainSignals; var loomL: Float; var loomR: Float }
    func run(connected: Bool, observe: Bool = true) -> (rows: [Row], rig: (coord: Coordinator, sim: MetalSim, session: ExternalIOSession, endpoint: ExternalIOLoopbackEndpoint), submits: [String?], membrane: [Float]) {
        let r = connected ? rig([envJSON, auxJSON], attach: [E], owner: E) : rig([envJSON, auxJSON])
        var rows: [Row] = [], submits: [String?] = []
        for q in 0..<(warm + driven + after) {
            if connected, observe, q >= warm, q < warm + driven {
                let now = r.sim.simMs
                submits.append(code(r.coord.externalNeural.submit(obsData(obsBase, seq: q - warm + 1, tick: now, until: now + 40, [("loom_left", 0.8)]),
                                                                  moduleID: E, receiveMonotonic: Double(q), now: now, neuronCount: n)))
            }
            guard let s = r.coord.advanceExternalIOQuantumForTesting(ticks: quantum) else { break }
            rows.append(Row(tick: r.sim.simMs, rateLoom: r.sim.rateLoom, signals: s, loomL: r.sim.loomL, loomR: r.sim.loomR))
        }
        return (rows, r, submits, r.sim.membrane())
    }
    let on = run(connected: true), off = run(connected: false), off2 = run(connected: false)
    check("run completed all quanta (\(warm + driven + after))", on.rows.count == 40 && off.rows.count == 40)
    check("every observation in the driven window was accepted", on.submits.count == driven && on.submits.allSatisfy { $0 == nil }, "\(on.submits.compactMap { $0 })")
    check("control is reproducible: two unconnected runs with the same seed have identical membrane state and signals",
          off.membrane == off2.membrane && zip(off.rows, off2.rows).allSatisfy { $0.signals.nervous == $1.signals.nervous && $0.rateLoom == $1.rateLoom })
    let peakOn = on.rows.map(\.rateLoom).max() ?? 0, peakOff = off.rows.map(\.rateLoom).max() ?? 0
    check("targeted population: LC4/LPLC2 rate is high when connected and silent in the control",
          peakOn > 50 && peakOff < 5, "peak \(peakOn) Hz vs control \(peakOff) Hz")
    let warmRows = on.rows[..<warm], drivenRows = on.rows[warm..<(warm + driven)], lateRows = on.rows[(warm + driven + after - 3)...]
    check("before the first frame the connected run equals the control (nothing applied early)",
          zip(warmRows, off.rows[..<warm]).allSatisfy { $0.rateLoom == $1.rateLoom && $0.signals.nervous == $1.signals.nervous })
    check("the adapter drove the left eye input only (loomL > 0, loomR == 0) while frames were valid",
          drivenRows.allSatisfy { $0.loomL > 0 && $0.loomR == 0 } && off.rows.allSatisfy { $0.loomL == 0 && $0.loomR == 0 },
          "loomL \(drivenRows.last?.loomL ?? -1)")
    check("decoded output: nervous rises with the loom, the control stays at 0",
          (drivenRows.map { $0.signals.nervous }.max() ?? 0) > 0.5 && off.rows.allSatisfy { $0.signals.nervous < 0.05 })
    func mean(_ xs: [CGFloat]) -> CGFloat { xs.isEmpty ? 0 : xs.reduce(0, +) / CGFloat(xs.count) }
    let turnOn = mean(drivenRows.map { $0.signals.turnBias }), turnOff = mean(off.rows[warm..<(warm + driven)].map { $0.signals.turnBias })
    check("decoded output: a left loom turns the fly negative (documented direction), clearly below the control at the same ticks",
          turnOn < turnOff - 0.1 && turnOn < 0, "mean turnBias \(turnOn) vs control \(turnOff)")
    check("decoded output: the abrupt loom fires the giant fiber (escape) when connected, never in the control",
          on.rows.contains { $0.signals.escape } && !off.rows.contains { $0.signals.escape })
    check("after the frames expire (valid_until) the drive is gone and the activity decays",
          lateRows.allSatisfy { $0.loomL == 0 } && (lateRows.map(\.rateLoom).max() ?? 1e9) < peakOn / 2,
          "late \(lateRows.map(\.rateLoom).max() ?? -1) vs peak \(peakOn)")

    // ---- action frames at the fixture endpoint -----------------------------------------------------------------
    let frames = on.rig.endpoint.received
    check("the owner's endpoint received action frames; the unconnected control has none",
          frames.count >= 10 && off.rig.endpoint.received.isEmpty && off.rig.coord.externalNeural.hasBindings == false, "\(frames.count) frames")
    let period = Int((1000.0 / 30).rounded(.up))
    check("frames are paced by the slowest declared rate and ordered on the sim clock",
          zip(frames, frames.dropFirst()).allSatisfy { $1.neuralTick - $0.neuralTick >= period && $1.seq == $0.seq + 1 }
            && frames.allSatisfy { $0.expiresTick == $0.neuralTick + period })
    check("envelope: target endpoint, session, epoch, decoder version, unique action ids",
          frames.allSatisfy { $0.targetEndpoint == E && $0.sessionID == "fixture-session" && $0.epoch == 1 && !$0.decoderVersion.isEmpty }
            && Set(frames.map(\.actionID)).count == frames.count)
    let envDesc = try? ExternalIOModuleDescriptor.decode(envJSON)
    var inRange = !frames.isEmpty, neuralOnly = true
    for f in frames {
        for a in f.actions {
            guard let schema = envDesc?.action(a.channelID) else { inRange = false; continue }
            if !["nervous", "turn_bias", "walk_drive", "wing_drive", "arousal", "escape"].contains(a.channelID) { neuralOnly = false }
            switch a.value {
            case .continuous(let v): if v.count != 1 || v[0] < schema.minimum! || v[0] > schema.maximum! { inRange = false }
            case .discrete(let c): if !schema.choices.contains(c) { inRange = false }
            }
        }
        // Wire round trip: JSON text carries doubles to ~15 digits, so values are compared within 1e-9.
        if let data = try? JSONSerialization.data(withJSONObject: f.jsonObject(descriptor: envDesc!)), let back = try? ExternalIOActionFrame.decode(data, descriptor: envDesc!) {
            let same = back.actions.count == f.actions.count && zip(back.actions, f.actions).allSatisfy { x, y in
                guard x.channelID == y.channelID else { return false }
                switch (x.value, y.value) {
                case (.continuous(let p), .continuous(let q)): return p.count == q.count && zip(p, q).allSatisfy { abs($0 - $1) < 1e-9 }
                case (.discrete(let p), .discrete(let q)): return p == q
                default: return false
                }
            }
            if !same || back.actionID != f.actionID || back.neuralTick != f.neuralTick || back.expiresTick != f.expiresTick { inRange = false }
        } else { inRange = false }
    }
    check("every action value is inside the descriptor's declared range/choices and survives the strict wire decode", inRange)
    check("only neural-output channels are filled (no move / mode_switch: no forward/turn -> game mapping)", neuralOnly)
    // linkage by tick: output frame == the sim's own motor lane sample at neural_tick; sensory record precedes it
    var linked = !frames.isEmpty, firstUp: ExternalIOActionFrame?
    for f in frames {
        guard let m = on.rig.sim.timeline.motorSlice(f.neuralTick...f.neuralTick).samples.first, m.tick == f.neuralTick else { linked = false; continue }
        func cont(_ id: String) -> Double? { f.actions.first { $0.channelID == id }.flatMap { if case .continuous(let v) = $0.value { return v[0] } else { return nil } } }
        let esc: Bool? = f.actions.first { $0.channelID == "escape" }.flatMap { if case .discrete(let c) = $0.value { return c == "true" } else { return nil } }
        // escape may be a latched pulse from a skipped frame, so it can only be MORE true than the lane sample
        if cont("nervous") != m.nervous || cont("turn_bias") != m.turnBias || cont("walk_drive") != m.walkDrive
            || cont("wing_drive") != m.wingDrive || cont("arousal") != m.arousal || (m.escape && esc != true) { linked = false }
        if firstUp == nil, (cont("nervous") ?? 0) > 0.5 { firstUp = f }
    }
    check("each action frame's values equal the sim's recorded motor sample at its neural_tick (decoder output, not an echo)", linked)
    let trace = on.rig.coord.externalNeural.trace(E)
    let sens = trace.filter { $0.kind == .sensory }, outs = trace.filter { $0.kind == .output }
    check("trace links sensory -> output by tick: input first applied at source_tick + 1, output records match the frames",
          sens.first?.tick == warm * quantum + 1 && sens.allSatisfy { $0.values == ["loom_left": 0.8] && $0.frameSeq != nil }
            && outs.map(\.tick) == frames.map(\.neuralTick) && outs.map(\.actionID) == frames.map { Optional($0.actionID) },
          "first sensory tick \(sens.first?.tick ?? -1)")
    check("the first strong decoded response comes after the first sensory input (causal order on the sim clock)",
          firstUp != nil && firstUp!.neuralTick > (sens.first?.tick ?? Int.max), "response at \(firstUp?.neuralTick ?? -1)")
    check("no module ever receives output while another does not own it: the owner is the only recipient",
          on.rig.session.owner == .module(E))

    // ---- an attached-but-idle module changes nothing in the brain (byte-identical to no module) --------------------
    let idle = run(connected: true, observe: false)
    check("attached + bound + owner but no observation: membrane and decoded signals identical to the unconnected control",
          idle.membrane == off.membrane && zip(idle.rows, off.rows).allSatisfy { $0.signals.nervous == $1.signals.nervous && $0.signals.turnBias == $1.signals.turnBias && $0.rateLoom == $1.rateLoom })

    // ---- other mapped inputs reach their existing paths -----------------------------------------------------------
    func driveOne(_ ch: String, _ v: Double, _ read: (MetalSim) -> Float) -> Float {
        let r = rig([envJSON], attach: [E])
        _ = r.coord.advanceExternalIOQuantumForTesting(ticks: 10)
        let now = r.sim.simMs
        _ = r.coord.externalNeural.submit(obsData(obsBase, seq: 1, tick: now, until: now + 50, [("loom_left", 0), (ch, v)]), moduleID: E, receiveMonotonic: 1, now: now, neuronCount: n)
        _ = r.coord.advanceExternalIOQuantumForTesting(ticks: 10)
        return read(r.sim)
    }
    check("loom_right -> MetalSim.loomR, air_puff -> MetalSim.airPuff (the existing loom/puff inputs)",
          driveOne("loom_right", 0.6, { $0.loomR }) == 0.6 && driveOne("air_puff", 0.4, { $0.airPuff }) == 0.4)
    let touchRig = rig([envJSON], attach: [E])
    _ = touchRig.coord.advanceExternalIOQuantumForTesting(ticks: 10)
    let tNow = touchRig.sim.simMs
    _ = touchRig.coord.externalNeural.submit(obsData(obsBase, seq: 1, tick: tNow, until: tNow + 50, [("loom_left", 0), ("touch", 0.5)]), moduleID: E, receiveMonotonic: 1, now: tNow, neuronCount: n)
    check("touch reaches the generic touch drive through SensoryModel (apply returns the same drive the FlyGym touch uses)",
          touchRig.coord.externalNeural.apply(to: touchRig.sim).touchDrive == SensoryModel.touchSourceDrive(strength: 0.5) && SensoryModel.touchSourceDrive(strength: 0.5) > 0)

    var withTaste = envJSON
    withTaste["observations"] = (envJSON["observations"] as! [Any]) + [channel("taste_sugar", unit: "normalized", min: 0, max: 1)]
    let tasteRig = rig([withTaste], attach: [E])
    _ = tasteRig.coord.advanceExternalIOQuantumForTesting(ticks: 10)
    let sNow = tasteRig.sim.simMs
    _ = tasteRig.coord.externalNeural.submit(obsData(obsBase, seq: 1, tick: sNow, until: sNow + 50, [("loom_left", 0), ("taste_sugar", 0.5)]), moduleID: E, receiveMonotonic: 1, now: sNow, neuronCount: n)
    _ = tasteRig.coord.advanceExternalIOQuantumForTesting(ticks: 10)
    check("taste_sugar reaches the sugar-GRN drive through SensoryModel.sugarTasteCurrent (coordinator's applied taste drive)",
          tasteRig.coord.labTasteSugarDrive == SensoryModel.sugarTasteCurrent(0.5, sensoryGate: 1) && tasteRig.coord.labTasteSugarDrive > 0,
          "drive \(tasteRig.coord.labTasteSugarDrive)")

    // ---- refusals: rejected with a code, state unchanged ------------------------------------------------------------
    let f = rig([envJSON, auxJSON], attach: [E], owner: E)
    let path = f.coord.externalNeural
    _ = f.coord.advanceExternalIOQuantumForTesting(ticks: 200)
    let now = f.sim.simMs
    let good = obsData(obsBase, seq: 5, tick: now, until: now + 30, [("loom_left", 0.5)])
    check("a valid frame is accepted (baseline for the refusals)", code(path.submit(good, moduleID: E, receiveMonotonic: 1, now: now, neuronCount: n)) == nil)
    let before = path.status(E)!, reqs = f.sim.directStimulationStatus().requests
    func refused(_ name: String, _ data: Data, _ want: String, now t: Int? = nil, module: String = E) {
        let got = code(path.submit(data, moduleID: module, receiveMonotonic: 2, now: t ?? now, neuronCount: n))
        check("refused \(name): \(want), stored state unchanged", got == want && path.status(E) == before && f.sim.directStimulationStatus().requests == reqs, "got \(got ?? "accepted")")
    }
    refused("unmapped declared channel (heading)", obsData(obsBase, seq: 6, tick: now, until: now + 30, [("loom_left", 0.5), ("heading", 10)]), "unmapped_channel")
    refused("undeclared channel", obsData(obsBase, seq: 6, tick: now, until: now + 30, [("loom_left", 0.5), ("mystery", 1)]), "invalid_frame")
    refused("injection channels the descriptor never declared", obsData(obsBase, seq: 6, tick: now, until: now + 30, [("loom_left", 0.5), ("inject_neuron", 5), ("inject_strength", 0.5)]), "invalid_frame")
    refused("expired frame (valid_until before the next tick)", obsData(obsBase, seq: 6, tick: now - 50, until: now, [("loom_left", 0.5)]), "expired")
    refused("other session", obsData(obsBase, seq: 6, tick: now, until: now + 30, session: "someone-else", [("loom_left", 0.5)]), "wrong_session")
    refused("duplicate/old seq", obsData(obsBase, seq: 5, tick: now, until: now + 30, [("loom_left", 0.5)]), "stale_seq")
    refused("source_tick in the future", obsData(obsBase, seq: 6, tick: now + 10, until: now + 30, [("loom_left", 0.5)]), "future_tick")
    refused("value out of range", obsData(obsBase, seq: 6, tick: now, until: now + 30, [("loom_left", 1.5)]), "invalid_frame")
    refused("module that is not bound", obsData(obsBase, seq: 6, tick: now, until: now + 30, [("loom_left", 0.5)]), "not_bound", module: A)
    refused("garbage bytes", Data("not json".utf8), "invalid_frame")
    check("the refusals above never changed what the sim was driven with (still the one accepted frame)",
          path.status(E)?.activeSeq == 5 && path.status(E)?.lastSeq == 5)
    // epoch: bind at epoch 2 -> epoch 1 is old, epoch 3 unknown
    let e2 = rig([envJSON], attach: [E], bind: false)
    _ = try? e2.coord.externalNeural.bind(E, sessionID: "fixture-session", epoch: 2)
    let e2before = e2.coord.externalNeural.status(E)
    check("old epoch refused (stale_epoch), future epoch refused (unknown_epoch), nothing stored",
          code(e2.coord.externalNeural.submit(obsData(obsBase, seq: 1, tick: 0, until: 30, epoch: 1, [("loom_left", 0.5)]), moduleID: E, receiveMonotonic: 1, now: 0, neuronCount: n)) == "stale_epoch"
            && code(e2.coord.externalNeural.submit(obsData(obsBase, seq: 1, tick: 0, until: 30, epoch: 3, [("loom_left", 0.5)]), moduleID: E, receiveMonotonic: 1, now: 0, neuronCount: n)) == "unknown_epoch"
            && e2.coord.externalNeural.status(E) == e2before)
    // wall_clock frames are V8.5 (runExternalIOClockChecks); here a wall_clock module may not send sim_tick frames
    var auxMapped = auxJSON
    auxMapped["observations"] = [channel("loom_left", unit: "normalized", min: 0, max: 1, optional: false)]
    var auxWall = auxMapped; auxWall["capabilities"] = ["observation_frames"]; auxWall["required_capabilities"] = ["observation_frames"]
    let wallSimTick = rig([auxWall], attach: [A])
    var wallSimTickObj = (try? JSONSerialization.jsonObject(with: obsData(obsBase, seq: 1, tick: 0, until: 30, [("loom_left", 0.5)]))) as? [String: Any] ?? [:]
    wallSimTickObj["module_id"] = A
    check("a wall_clock module may not send sim_tick frames (unsupported_timebase), nothing stored",
          code(wallSimTick.coord.externalNeural.submit((try? JSONSerialization.data(withJSONObject: wallSimTickObj)) ?? Data(), moduleID: A, receiveMonotonic: 1, now: 0, neuronCount: n)) == "unsupported_timebase"
            && wallSimTick.coord.externalNeural.status(A)?.activeSeq == nil)
    // lockstep auxiliary with a mapped channel works but gets no actions
    var auxLock = auxMapped
    auxLock["clock_mode"] = "lockstep"; auxLock["capabilities"] = ["observation_frames", "lockstep_clock"]; auxLock["required_capabilities"] = ["observation_frames"]
    let ax = rig([auxLock], attach: [A])
    var auxBase = obsBase; auxBase["module_id"] = A
    _ = ax.coord.advanceExternalIOQuantumForTesting(ticks: 20)
    let axNow = ax.sim.simMs
    check("an auxiliary module's declared sensory channel is accepted and drives the brain", code(ax.coord.externalNeural.submit(obsData(auxBase, seq: 1, tick: axNow, until: axNow + 40, [("loom_left", 0.8)]), moduleID: A, receiveMonotonic: 1, now: axNow, neuronCount: n)) == nil)
    var axPeak: Float = 0
    for _ in 0..<10 { _ = ax.coord.advanceExternalIOQuantumForTesting(ticks: 20); axPeak = max(axPeak, ax.sim.rateLoom) }
    check("...but it never gets action frames: asked directly, mode_violation; the pump delivers none",
          { if case .failure(let e) = ax.coord.externalNeural.actionFrame(for: A, signals: probe, tick: ax.sim.simMs) { return e.code == .modeViolation } else { return false } }()
            && ax.endpoint.received.isEmpty && !ax.session.permits(A, channel: "loom_left", output: true) && axPeak > 10, "auxiliary peak \(axPeak) Hz")
    // not the owner / not attached / out-of-range decoder values
    let notOwner = rig([envJSON], attach: [E])
    check("an external_environment module that does not own body output gets no action (not_owner) and the pump delivers none",
          { if case .failure(let e) = notOwner.coord.externalNeural.actionFrame(for: E, signals: probe, tick: 100) { return e.code == .notOwner } else { return false } }()
            && { _ = notOwner.coord.advanceExternalIOQuantumForTesting(ticks: 100); return notOwner.endpoint.received.isEmpty }())
    var bad = probe; bad.walkDrive = 5   // a decoder value outside the declared range yields no frame, not a clamped one
    let ownerPath = f.coord.externalNeural
    let seqBefore = ownerPath.status(E)?.actionSeq
    check("a decoder value outside the declared range produces no action frame (decoder_fault), not a clamped one",
          { if case .failure(let e) = ownerPath.actionFrame(for: E, signals: bad, tick: 999) { return e.code == .decoderFault } else { return false } }()
            && ownerPath.decoderFaults == 1 && ownerPath.status(E)?.actionSeq == seqBefore)
    // detach stops the input and the output
    try? f.session.releaseOutput(E)
    check("after the owner releases output no action frame is produced (not_owner)", { if case .failure(let e) = ownerPath.actionFrame(for: E, signals: probe, tick: 1000) { return e.code == .notOwner } else { return false } }())
    _ = f.coord.advanceExternalIOQuantumForTesting(ticks: 20)
    try? f.session.detach(E)
    _ = f.coord.advanceExternalIOQuantumForTesting(ticks: 20)
    check("a detached module drives nothing: the held observation is dropped and new frames are refused (not_attached)",
          f.sim.loomL == 0 && ownerPath.status(E)?.activeSeq == nil
            && code(ownerPath.submit(obsData(obsBase, seq: 9, tick: f.sim.simMs, until: f.sim.simMs + 30, [("loom_left", 0.5)]), moduleID: E, receiveMonotonic: 3, now: f.sim.simMs, neuronCount: n)) == "not_attached")

    // ---- raw neural injection: only with the explicit capability ------------------------------------------------------
    func inject(capable: Bool) -> (accepted: String?, requests: Int, escaped: Bool, loom: Float) {
        let r = rig([rawEnv(capable: capable)], attach: [E])
        _ = r.coord.advanceExternalIOQuantumForTesting(ticks: 20)
        let t = r.sim.simMs
        let res = code(r.coord.externalNeural.submit(obsData(obsBase, seq: 1, tick: t, until: t + 10, [("loom_left", 0), ("inject_neuron", Double(r.sim.gf[0])), ("inject_strength", 1)]),
                                                     moduleID: E, receiveMonotonic: 1, now: t, neuronCount: n))
        var escaped = false
        for _ in 0..<3 { if r.coord.advanceExternalIOQuantumForTesting(ticks: 10)?.escape == true { escaped = true } }
        return (res, r.sim.directStimulationStatus().requests, escaped, r.sim.loomL)
    }
    let withCap = inject(capable: true), without = inject(capable: false)
    check("descriptor with capability raw_neural_injection: the injection reaches MetalSim.stimulate and fires the giant fiber",
          withCap.accepted == nil && withCap.requests == 1 && withCap.escaped && withCap.loom == 0, "\(withCap)")
    check("same channels without the capability: bind refuses them (missing_capability), the frame is refused, no stimulation, no escape",
          without.accepted == "missing_capability" && without.requests == 0 && !without.escaped, "\(without)")
    check("the shipped fixture descriptor offers no raw injection (capability must be explicit)",
          !((envJSON["capabilities"] as? [String]) ?? []).contains("raw_neural_injection"))
    let rawBad = rig([rawEnv(capable: true)], attach: [E])
    _ = rawBad.coord.advanceExternalIOQuantumForTesting(ticks: 10)
    let rt = rawBad.sim.simMs
    func rawCode(_ neuron: Double, _ strength: Double, _ until: Int, seq: Int) -> String? {
        code(rawBad.coord.externalNeural.submit(obsData(obsBase, seq: seq, tick: rt, until: until, [("loom_left", 0), ("inject_neuron", neuron), ("inject_strength", strength)]), moduleID: E, receiveMonotonic: 1, now: rt, neuronCount: n))
    }
    let rawBefore = rawBad.coord.externalNeural.status(E), rawReq = rawBad.sim.directStimulationStatus().requests
    check("raw injection validation: neuron index outside the sim, fractional index, over-long window, half a pair are refused (invalid_injection) with nothing stored",
          rawCode(Double(n), 0.5, rt + 5, seq: 1) == "invalid_injection" && rawCode(3.5, 0.5, rt + 5, seq: 1) == "invalid_injection"
            && rawCode(3, 0.5, rt + ExternalIOSensoryMap.maxInjectionMs + 1, seq: 1) == "invalid_injection"
            && code(rawBad.coord.externalNeural.submit(obsData(obsBase, seq: 1, tick: rt, until: rt + 5, [("loom_left", 0), ("inject_neuron", 3)]), moduleID: E, receiveMonotonic: 1, now: rt, neuronCount: n)) == "invalid_injection"
            && rawBad.coord.externalNeural.status(E) == rawBefore && rawBad.sim.directStimulationStatus().requests == rawReq)
}
#endif

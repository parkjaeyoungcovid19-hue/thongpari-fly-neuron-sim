// ExternalIONeuralPath.swift — V8.4 round-trip data path for external I/O modules:
//
//   ObservationFrame -> sensory adapter -> EXISTING sim inputs (Coordinator+Neural)
//   -> existing decoder (SignalBuilder -> BrainSignals) -> ActionFrame -> module endpoint.
//
// Nothing here adds a neuron mapping, gain or SimParams value. The adapter only
// forwards declared observation channels onto sensory inputs the sim already
// has; channels with no such input are refused with a code (`unmapped_channel`).
//
//   observation channel   existing input it feeds (all merged by max with the other sources,
//                         see `advanceNeuralQuantum`)                         unit   range
//   loom_left             MetalSim.loomL  -> LC4/LPLC2 left (cursor/window/FlyGym loom path) normalized 0...1
//   loom_right            MetalSim.loomR  -> LC4/LPLC2 right                                 normalized 0...1
//   air_puff              MetalSim.airPuff -> Role.sens (cursor-speed path)                  normalized 0...1
//   touch                 .touchGeneric drive on Role.sens via SensoryModel.touchSourceDrive/touch  normalized 0...1
//   taste_sugar           .tasteSugar drive on the sugar GRNs via SensoryModel.sugarTasteCurrent    normalized 0...1
//   inject_neuron +       MetalSim.stimulate([index], strength, durationMs) — RAW direct current,
//   inject_strength       only when the descriptor offers capability `raw_neural_injection`
//                         (already part of the V8.1 vocabulary/schema). unit count / none
//
// Output: the action channels a descriptor declares under the snake_case NAME of a non-body-side
// `ExternalIONeuralOutput` field (nervous, turn_bias, walk_drive, groom_drive, wing_drive,
// arousal, escape, backward) are filled from the `BrainSignals` that `SignalBuilder`
// produced for that tick. Every other action channel (e.g. a game's `move`) is never
// filled: forward/turn are not translated into game actions. Only the body-output owner
// (external_environment, `ExternalIOSession.owner`) receives action frames.
//
// Policy: a frame that is stale, expired, from another session/epoch, unmapped,
// unauthorised or out of range changes NOTHING (all checks precede any mutation).
// Latest-wins queueing, dedup and slow-peer handling are V8.6.
//
// V8.5 clocks. A `lockstep` module sends `sim_tick` frames and everything above is in sim ticks.
// A `wall_clock` module (interactive runs only, see `ExternalIOSession.enterRunMode`) sends
// `wall_clock` frames: its `source_tick` / `valid_until` are integer MILLISECONDS on the PEER's own
// clock, never sim ticks, so they are never compared with the sim clock (no `future_tick`). The host
// keeps the two clocks apart: the peer's source time, and its own `receive_monotonic_time`
// (seconds, `hostClock` = `ProcessInfo.systemUptime`). Only the declared validity
// `valid_until - source_tick` (ms) is used, as host expiry = receive_monotonic_time + validity
// (inclusive; checked at submit and at every apply). A wall frame is applied at the host's next
// tick after receipt and the applied sim tick is the trace record's `tick`. seq/epoch/session
// ordering is unchanged. Raw injection is sim-tick timed, so a wall_clock module cannot use it.
import Foundation

struct ExternalIOPathError: Error, Equatable, CustomStringConvertible {
    enum Code: String {
        case notBound = "not_bound", notAttached = "not_attached", invalidFrame = "invalid_frame"
        case wrongSession = "wrong_session", staleEpoch = "stale_epoch", unknownEpoch = "unknown_epoch"
        case staleSeq = "stale_seq", expired = "expired", futureTick = "future_tick"
        case unsupportedTimebase = "unsupported_timebase", clockMismatch = "clock_mismatch"
        case unmappedChannel = "unmapped_channel", incompatibleChannel = "incompatible_channel"
        case missingCapability = "missing_capability", invalidInjection = "invalid_injection"
        case modeViolation = "mode_violation", notOwner = "not_owner"
        case noNeuralChannels = "no_neural_channels", decoderFault = "decoder_fault"
    }
    let code: Code
    let detail: String
    var description: String { "\(code.rawValue): \(detail)" }
}

enum ExternalIOSensoryInput: String, CaseIterable {
    case loomLeft = "loom_left", loomRight = "loom_right", airPuff = "air_puff"
    case touch = "touch", tasteSugar = "taste_sugar"
}

/// What the adapter hands to `advanceNeuralQuantum` for one quantum. `.zero` when no module is active.
struct ExternalIOSensoryDrive: Equatable {
    var loomLeft: Float = 0, loomRight: Float = 0, airPuff: Float = 0
    var touchDrive: Float = 0     // SensoryModel.touchSourceDrive (same scale as `labTouchDrive`)
    var tasteSugar: Float = 0     // contact 0...1, same scale as `FlyGymSensoryMap.sugarTaste`
    static let zero = ExternalIOSensoryDrive()
    var isZero: Bool { self == .zero }
    mutating func mergeMax(_ o: ExternalIOSensoryDrive) {
        loomLeft = max(loomLeft, o.loomLeft); loomRight = max(loomRight, o.loomRight)
        airPuff = max(airPuff, o.airPuff); touchDrive = max(touchDrive, o.touchDrive)
        tasteSugar = max(tasteSugar, o.tasteSugar)
    }
}

enum ExternalIOSensoryMap {
    static let injectionNeuron = "inject_neuron", injectionStrength = "inject_strength"
    static let injectionCapability = "raw_neural_injection"
    /// Safety bound on one raw injection window (ms of sim time). Not a sim parameter.
    static let maxInjectionMs = 1000
    static var allChannels: [String] { ExternalIOSensoryInput.allCases.map { $0.rawValue } }

    /// A mapped sensory channel must be one scalar in 0...1 (the existing inputs are 0..1 scalars).
    static func compatible(_ c: ExternalIOChannelSchema) -> Bool {
        if c.channelID == injectionNeuron { return c.kind == .continuous && c.unit == "count" && c.length == 1 && c.minimum! >= 0 }
        if c.channelID == injectionStrength { return c.kind == .continuous && c.unit == "none" && c.length == 1 && c.minimum! >= 0 && c.maximum! <= 1 }
        return c.kind == .continuous && c.unit == "normalized" && c.length == 1 && c.minimum! >= 0 && c.maximum! <= 1
    }

    static func drive(_ input: ExternalIOSensoryInput, _ v: Double) -> ExternalIOSensoryDrive {
        var d = ExternalIOSensoryDrive.zero
        switch input {
        case .loomLeft: d.loomLeft = Float(v)
        case .loomRight: d.loomRight = Float(v)
        case .airPuff: d.airPuff = Float(v)
        case .touch: d.touchDrive = SensoryModel.touchSourceDrive(strength: v)
        case .tasteSugar: d.tasteSugar = Float(v)
        }
        return d
    }
}

/// The existing decoder's values, by `ExternalIONeuralOutput` field name (body-side fields are not neural).
enum ExternalIONeuralDecoder {
    static let version = "signalbuilder-v1"
    static func value(_ name: String, _ s: BrainSignals) -> Double? {
        switch name {
        case "escape": return s.escape ? 1 : 0
        case "nervous": return Double(s.nervous)
        case "turnBias": return Double(s.turnBias)
        case "backward": return s.backward ? 1 : 0
        case "walkDrive": return Double(s.walkDrive)
        case "groomDrive": return Double(s.groomDrive)
        case "wingDrive": return Double(s.wingDrive)
        case "arousal": return Double(s.arousal)
        default: return nil
        }
    }
    static var servable: [ExternalIONeuralOutputField] { ExternalIONeuralOutput.fields.filter { !$0.bodySide } }
    /// Channel ids are lowercase identifiers, so `walkDrive` is declared as `walk_drive`.
    static func channelID(_ field: String) -> String {
        field.reduce(into: "") { $0 += $1.isUppercase ? "_" + $1.lowercased() : String($1) }
    }
}

/// V8.5: the two clocks of a wall_clock frame, kept apart. `sourceTime` is the PEER's clock (ms, never a
/// sim tick); `receiveMonotonic` is the host's (s); `hostExpiry` = receive + declared validity (host s).
struct ExternalIOFrameClock: Equatable {
    let sourceTime: Int
    let receiveMonotonic: Double
    let hostExpiry: Double
}

/// One tick-linked record: sensory input applied from `tick`, raw injection, or an action frame
/// computed after `tick` (= `neural_tick`). `tick` is the sim clock, never wall time; for a wall_clock
/// frame it is the sim tick the frame was applied at and `clock` carries source/receive time.
struct ExternalIOTraceRecord: Equatable {
    enum Kind: String { case sensory, injection, output }
    let kind: Kind
    let moduleID: String
    let tick: Int
    let frameSeq: Int?
    let actionID: String?
    let values: [String: Double]
    var clock: ExternalIOFrameClock? = nil   // nil for lockstep frames
}

/// Result of `bind`: what is connected, what is refused (with codes), what is served as output.
struct ExternalIOBindReport: Equatable {
    var sensory: [String: ExternalIOSensoryInput] = [:]
    var injection = false
    var refused: [String: ExternalIOPathError.Code] = [:]   // observation channels never connected
    var served: [String] = []                               // action channels filled from neural output
    var unserved: [String: ExternalIOPathError.Code] = [:]  // action channels the host never fills
}

struct ExternalIOPathStatus: Equatable {
    let lastSeq: Int, activeSeq: Int?, activeValidUntil: Int?, injectionPending: Bool, actionSeq: Int, traceCount: Int
    var activeHostExpiry: Double? = nil
}

/// In-process fixture endpoint (no socket): records the action frames it was handed.
final class ExternalIOLoopbackEndpoint {
    private let lock = NSLock()
    private var frames: [ExternalIOActionFrame] = []
    var received: [ExternalIOActionFrame] { lock.lock(); defer { lock.unlock() }; return frames }
    func receive(_ f: ExternalIOActionFrame) {
        lock.lock(); frames.append(f); if frames.count > 256 { frames.removeFirst() }; lock.unlock()
    }
}

final class ExternalIONeuralPath {
    let session: ExternalIOSession
    private let lock = NSLock()
    private let traceLimit = 2048

    private struct Active {
        var drive: ExternalIOSensoryDrive; var validUntil: Int; var seq: Int; var values: [String: Double]
        var clock: ExternalIOFrameClock? = nil   // wall_clock frames expire on host time (`validUntil` is then Int.max)
    }
    private struct Injection { var neuron: Int; var strength: Float; var validUntil: Int; var seq: Int }
    private struct Served { let field: ExternalIONeuralOutputField; let schema: ExternalIOChannelSchema }
    private struct Binding {
        let descriptor: ExternalIOModuleDescriptor
        let sessionID: String
        let epoch: Int
        var report = ExternalIOBindReport()
        var served: [Served] = []
        var periodTicks = 1
        var lastSeq = 0
        var active: Active?
        var injection: Injection?
        var actionSeq = 0
        var lastActionTick: Int?
        var escapeLatch = false
        var endpoint: ((ExternalIOActionFrame) -> Void)?
        var trace: [ExternalIOTraceRecord] = []
    }
    private var bindings: [String: Binding] = [:]
    private var _faults = 0

    init(session: ExternalIOSession) { self.session = session }

    /// Host monotonic seconds, the clock `receive_monotonic_time` is stamped from. Tests replace it; set before use.
    var hostClock: () -> Double = { ProcessInfo.processInfo.systemUptime }

    /// Action frames dropped because the decoded values failed the strict action decode (never expected).
    var decoderFaults: Int { lock.lock(); defer { lock.unlock() }; return _faults }
    var hasBindings: Bool { lock.lock(); defer { lock.unlock() }; return !bindings.isEmpty }
    func trace(_ id: String) -> [ExternalIOTraceRecord] { lock.lock(); defer { lock.unlock() }; return bindings[id]?.trace ?? [] }
    /// What the path currently holds for `id`: the stored-state digest tests compare around a refusal.
    func status(_ id: String) -> ExternalIOPathStatus? {
        lock.lock(); defer { lock.unlock() }
        guard let b = bindings[id] else { return nil }
        return ExternalIOPathStatus(lastSeq: b.lastSeq, activeSeq: b.active?.seq, activeValidUntil: b.active?.validUntil,
                                    injectionPending: b.injection != nil, actionSeq: b.actionSeq, traceCount: b.trace.count,
                                    activeHostExpiry: b.active?.clock?.hostExpiry)
    }
    func report(_ id: String) -> ExternalIOBindReport? { lock.lock(); defer { lock.unlock() }; return bindings[id]?.report }

    private func err(_ c: ExternalIOPathError.Code, _ d: String) -> ExternalIOPathError { ExternalIOPathError(code: c, detail: d) }
    private func live(_ id: String) -> Bool {
        guard let st = session.lifecycle(id) else { return false }
        return [.attached, .ready, .running].contains(st)
    }

    // MARK: Bind

    /// Connect an attached module. Observation channels with no existing sensory input (or whose
    /// declared range/unit does not fit it, or raw injection without the capability) are refused
    /// individually; a REQUIRED channel that is refused makes the bind fail, since no frame could
    /// ever be valid. Neural-named action channels whose declared range does not contain the
    /// decoder's range are not served. Nothing is changed on failure.
    @discardableResult
    func bind(_ id: String, sessionID: String, epoch: Int) throws -> ExternalIOBindReport {
        lock.lock(); defer { lock.unlock() }
        guard let module = session.registry.module(id) else { throw err(.notBound, "unknown module \(id)") }
        guard live(id) else { throw err(.notAttached, "\(id) is not attached") }
        guard bindings[id] == nil else { throw err(.notBound, "\(id) is already bound") }
        guard epoch >= 1, !sessionID.isEmpty else { throw err(.invalidFrame, "session id/epoch required") }
        let d = module.descriptor
        if d.clockMode == .wallClock, session.runMode == .deterministic {
            throw err(.clockMismatch, "\(id) is wall_clock; the run is deterministic")
        }
        var b = Binding(descriptor: d, sessionID: sessionID, epoch: epoch)
        let hasRaw = d.capabilities.contains(ExternalIOSensoryMap.injectionCapability)
        for c in d.observations {
            if let input = ExternalIOSensoryInput(rawValue: c.channelID) {
                if ExternalIOSensoryMap.compatible(c) { b.report.sensory[c.channelID] = input } else { b.report.refused[c.channelID] = .incompatibleChannel }
            } else if c.channelID == ExternalIOSensoryMap.injectionNeuron || c.channelID == ExternalIOSensoryMap.injectionStrength {
                if !hasRaw { b.report.refused[c.channelID] = .missingCapability }
                else if d.clockMode == .wallClock { b.report.refused[c.channelID] = .unsupportedTimebase }   // sim-tick timed
                else if !ExternalIOSensoryMap.compatible(c) { b.report.refused[c.channelID] = .incompatibleChannel }
            } else {
                b.report.refused[c.channelID] = .unmappedChannel
            }
        }
        let n = ExternalIOSensoryMap.injectionNeuron, s = ExternalIOSensoryMap.injectionStrength
        b.report.injection = hasRaw && b.report.refused[n] == nil && b.report.refused[s] == nil
            && d.observation(n) != nil && d.observation(s) != nil
        if (d.observation(n) != nil) != (d.observation(s) != nil) {   // one half alone can never form an injection
            for k in [n, s] where d.observation(k) != nil { b.report.refused[k] = .incompatibleChannel }
        }
        if let bad = d.observations.first(where: { !$0.optional && b.report.refused[$0.channelID] != nil }) {
            throw err(b.report.refused[bad.channelID]!, "required observation channel '\(bad.channelID)' cannot be connected")
        }
        if d.attachMode == .externalEnvironment {
            for c in d.actions {
                guard let f = ExternalIONeuralDecoder.servable.first(where: { ExternalIONeuralDecoder.channelID($0.name) == c.channelID }) else {
                    b.report.unserved[c.channelID] = ExternalIOPathError.Code.unmappedChannel; continue
                }
                let fits: Bool
                switch (f.kind, c.kind) {
                case (.continuous, .continuous):
                    fits = c.length == 1 && c.unit == f.unit && c.minimum! <= f.min && c.maximum! >= f.max
                case (.discrete, .discrete):
                    fits = c.choices.contains("true") && c.choices.contains("false")
                default: fits = false
                }
                if fits { b.served.append(Served(field: f, schema: c)); b.report.served.append(c.channelID) }
                else { b.report.unserved[c.channelID] = .incompatibleChannel }
            }
            let slowest = b.served.map { $0.schema.rateHz }.min() ?? 30
            b.periodTicks = max(1, Int((1000 / slowest).rounded(.up)))
        }
        bindings[id] = b
        return b.report
    }

    func unbind(_ id: String) { lock.lock(); bindings[id] = nil; lock.unlock() }

    /// Where this module's action frames go (in-process; the fixture loopback, a bridge later).
    func setEndpoint(_ id: String, _ handler: ((ExternalIOActionFrame) -> Void)?) {
        lock.lock(); bindings[id]?.endpoint = handler; lock.unlock()
    }

    /// Sim reset: drop held input/pending injection and output pacing (the peer keeps seq/epoch).
    func clearRuntime() {
        lock.lock()
        for k in bindings.keys { bindings[k]?.active = nil; bindings[k]?.injection = nil; bindings[k]?.lastActionTick = nil; bindings[k]?.escapeLatch = false }
        lock.unlock()
    }

    // MARK: Observation in

    /// Strict-decode `data` against the module's descriptor, then `submit`.
    @discardableResult
    func submit(_ data: Data, moduleID: String, receiveMonotonic: Double, now: Int, neuronCount: Int) -> Result<Void, ExternalIOPathError> {
        lock.lock()
        let d = bindings[moduleID]?.descriptor
        lock.unlock()
        guard let d else { return .failure(err(.notBound, "\(moduleID) is not bound")) }
        do {
            return submit(try ExternalIOObservationFrame.decode(data, descriptor: d, receiveMonotonic: receiveMonotonic), now: now, neuronCount: neuronCount)
        } catch let e as ExternalIOError {
            return .failure(err(.invalidFrame, e.description))
        } catch { return .failure(err(.invalidFrame, "\(error)")) }
    }

    /// `now` = ticks the sim has completed (`sim.simMs`); the frame can first affect tick `now + 1`.
    /// All checks run before anything is stored, so a refusal leaves every state untouched.
    @discardableResult
    func submit(_ f: ExternalIOObservationFrame, now: Int, neuronCount: Int) -> Result<Void, ExternalIOPathError> {
        lock.lock(); defer { lock.unlock() }
        guard var b = bindings[f.moduleID] else { return .failure(err(.notBound, "\(f.moduleID) is not bound")) }
        guard live(f.moduleID), f.channels.allSatisfy({ session.permits(f.moduleID, channel: $0.channelID, output: false) }) else {
            return .failure(err(.notAttached, "\(f.moduleID) may not send observations now"))
        }
        guard f.sessionID == b.sessionID else { return .failure(err(.wrongSession, "\(f.sessionID) != \(b.sessionID)")) }
        guard f.epoch == b.epoch else {
            return .failure(err(f.epoch < b.epoch ? .staleEpoch : .unknownEpoch, "epoch \(f.epoch), current \(b.epoch)"))
        }
        let wall = b.descriptor.clockMode == .wallClock
        guard f.timebase == (wall ? .wallClock : .simTick) else {
            return .failure(err(.unsupportedTimebase, "\(b.descriptor.clockMode.rawValue) module must send \(wall ? "wall_clock" : "sim_tick") frames"))
        }
        guard f.seq > b.lastSeq else { return .failure(err(.staleSeq, "seq \(f.seq) <= \(b.lastSeq)")) }
        var clock: ExternalIOFrameClock?
        if wall {   // peer source time is never a sim tick: expiry is host receive time + declared validity
            let c = ExternalIOFrameClock(sourceTime: f.sourceTick, receiveMonotonic: f.receiveMonotonicTime,
                                         hostExpiry: f.receiveMonotonicTime + Double(f.validUntil - f.sourceTick) / 1000)
            let hostNow = hostClock()
            guard c.hostExpiry >= hostNow else { return .failure(err(.expired, "host expiry \(c.hostExpiry) s < host now \(hostNow) s")) }
            clock = c
        } else {
            guard f.validUntil >= now + 1 else { return .failure(err(.expired, "valid_until \(f.validUntil) < next tick \(now + 1)")) }
            guard f.sourceTick <= now else { return .failure(err(.futureTick, "source_tick \(f.sourceTick) > sim tick \(now)")) }
        }

        var drive = ExternalIOSensoryDrive.zero
        var values: [String: Double] = [:]
        var injNeuron: Double?, injStrength: Double?
        for c in f.channels {
            guard case .continuous(let v) = c.value, let x = v.first else {
                return .failure(err(.unmappedChannel, "'\(c.channelID)' is not a scalar sensory channel"))
            }
            if let code = b.report.refused[c.channelID] { return .failure(err(code, "channel '\(c.channelID)' is not connected")) }
            if let input = b.report.sensory[c.channelID] {
                drive.mergeMax(ExternalIOSensoryMap.drive(input, x)); values[c.channelID] = x
            } else if c.channelID == ExternalIOSensoryMap.injectionNeuron { injNeuron = x }
            else if c.channelID == ExternalIOSensoryMap.injectionStrength { injStrength = x }
            else { return .failure(err(.unmappedChannel, "'\(c.channelID)' has no existing sensory input")) }
        }
        var injection: Injection?
        if injNeuron != nil || injStrength != nil {
            guard b.report.injection else { return .failure(err(.missingCapability, "raw neural injection not offered")) }
            guard let i = injNeuron, let s = injStrength else { return .failure(err(.invalidInjection, "inject_neuron and inject_strength go together")) }
            guard i == i.rounded(), i >= 0, Int(i) < neuronCount else { return .failure(err(.invalidInjection, "neuron index \(i) not in 0..<\(neuronCount)")) }
            guard f.validUntil - now <= ExternalIOSensoryMap.maxInjectionMs else { return .failure(err(.invalidInjection, "injection window > \(ExternalIOSensoryMap.maxInjectionMs) ms")) }
            injection = Injection(neuron: Int(i), strength: Float(s), validUntil: f.validUntil, seq: f.seq)
            values[ExternalIOSensoryMap.injectionNeuron] = i; values[ExternalIOSensoryMap.injectionStrength] = s
        }
        // Commit: the newest valid frame replaces the whole previous observation (single slot, latest wins).
        b.lastSeq = f.seq
        let sensoryValues = values.filter { b.report.sensory[$0.key] != nil }
        b.active = sensoryValues.isEmpty ? nil : Active(drive: drive, validUntil: wall ? Int.max : f.validUntil, seq: f.seq, values: sensoryValues, clock: clock)
        if injection != nil { b.injection = injection }
        bindings[f.moduleID] = b
        return .success(())
    }

    // MARK: Into the sim

    /// Call at the top of each neural quantum (simulation-owner thread, before `step`).
    /// Expired or detached input is dropped; a raw injection is handed to `MetalSim.stimulate`
    /// once. Returns the merged sensory drive for the quantum's first tick (`.zero` with no module).
    func apply(to sim: MetalSim) -> ExternalIOSensoryDrive {
        lock.lock(); defer { lock.unlock() }
        guard !bindings.isEmpty else { return .zero }
        let tick = sim.simMs + 1
        let hostNow = hostClock()
        var total = ExternalIOSensoryDrive.zero
        for id in bindings.keys.sorted() {
            guard var b = bindings[id] else { continue }
            if !live(id) { b.active = nil; b.injection = nil }
            if let a = b.active, tick > a.validUntil || a.clock.map({ hostNow > $0.hostExpiry }) == true { b.active = nil }
            if let inj = b.injection {
                b.injection = nil
                if tick <= inj.validUntil {
                    sim.stimulate([inj.neuron], strength: inj.strength, durationMs: inj.validUntil - tick + 1)
                    sim.eventWindows.noteEvent(kind: "external_raw_injection", source: .directNeural, appliedTick: tick,
                                               appliedTickOrigin: "external_io \(id): simMs \(sim.simMs) + 1 at application")
                    append(&b, ExternalIOTraceRecord(kind: .injection, moduleID: id, tick: tick, frameSeq: inj.seq, actionID: nil,
                                                     values: ["neuron": Double(inj.neuron), "strength": Double(inj.strength)]))
                }
            }
            if let a = b.active {
                total.mergeMax(a.drive)
                append(&b, ExternalIOTraceRecord(kind: .sensory, moduleID: id, tick: tick, frameSeq: a.seq, actionID: nil, values: a.values, clock: a.clock))
            }
            bindings[id] = b
        }
        return total
    }

    private func append(_ b: inout Binding, _ r: ExternalIOTraceRecord) {
        b.trace.append(r)
        if b.trace.count > traceLimit { b.trace.removeFirst(b.trace.count - traceLimit) }
    }

    // MARK: Action out

    /// The action frame for `id` from the decoder's `signals`, computed after `tick` sim ticks.
    /// Only the body-output owner gets one (auxiliary: `mode_violation`). Values pass through the
    /// strict action decode, so an out-of-range value yields no frame rather than a clamped one.
    func actionFrame(for id: String, signals s: BrainSignals, tick: Int) -> Result<ExternalIOActionFrame, ExternalIOPathError> {
        lock.lock(); defer { lock.unlock() }
        return buildLocked(id, s, tick)
    }

    private func buildLocked(_ id: String, _ s: BrainSignals, _ tick: Int) -> Result<ExternalIOActionFrame, ExternalIOPathError> {
        guard var b = bindings[id] else { return .failure(err(.notBound, "\(id) is not bound")) }
        guard b.descriptor.attachMode == .externalEnvironment else { return .failure(err(.modeViolation, "\(id) is auxiliary and receives no actions")) }
        guard session.owner == .module(id) else { return .failure(err(.notOwner, "\(id) does not own body output")) }
        guard live(id) else { return .failure(err(.notAttached, "\(id) is not attached")) }
        guard !b.served.isEmpty else { return .failure(err(.noNeuralChannels, "\(id) declares no neural-output action channel")) }
        b.actionSeq += 1
        let actionID = "act-\(b.epoch)-\(b.actionSeq)"
        var entries: [[String: Any]] = [], values: [String: Double] = [:]
        for sv in b.served {
            guard var v = ExternalIONeuralDecoder.value(sv.field.name, s) else { continue }
            if sv.field.name == "escape", b.escapeLatch { v = 1 }   // a pulse that fell between paced frames is not lost
            values[sv.field.name] = v
            switch sv.field.kind {
            case .discrete: entries.append(["channel_id": sv.schema.channelID, "choice": v >= 0.5 ? "true" : "false"])
            default: entries.append(["channel_id": sv.schema.channelID, "unit": sv.schema.unit, "values": [v]])
            }
        }
        let obj: [String: Any] = ["type": "action_frame", "api_version": ExternalIOVocabulary.apiVersion, "target_endpoint": id,
                                  "session_id": b.sessionID, "epoch": b.epoch, "seq": b.actionSeq, "action_id": actionID,
                                  "neural_tick": tick, "decoder_version": ExternalIONeuralDecoder.version,
                                  "expires_tick": tick + b.periodTicks, "actions": entries]
        guard let frame = try? ExternalIOActionFrame.decode(obj, descriptor: b.descriptor) else {
            _faults += 1   // `b` (incl. the seq bump) is discarded: nothing was delivered
            return .failure(err(.decoderFault, "decoded values left the declared ranges"))
        }
        b.lastActionTick = tick; b.escapeLatch = false
        append(&b, ExternalIOTraceRecord(kind: .output, moduleID: id, tick: tick, frameSeq: b.actionSeq, actionID: actionID, values: values))
        bindings[id] = b
        return .success(frame)
    }

    /// Per-quantum output pump (called after `SignalBuilder.make`). Owners with an endpoint get a frame
    /// at most every `periodTicks` (the slowest declared channel rate); everyone else gets nothing.
    func deliverActions(signals s: BrainSignals, tick: Int) {
        var out: [(ExternalIOActionFrame, (ExternalIOActionFrame) -> Void)] = []
        lock.lock()
        if case .module(let id) = session.owner, var b = bindings[id], let sink = b.endpoint {
            if s.escape { b.escapeLatch = true; bindings[id] = b }
            if b.lastActionTick.map({ tick - $0 >= b.periodTicks }) ?? true, case .success(let f) = buildLocked(id, s, tick) {
                out.append((f, sink))
            }
        }
        lock.unlock()
        for (f, sink) in out { sink(f) }
    }
}

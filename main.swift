// System-wide 10-band equalizer for macOS 14.2+
// Uses Core Audio process taps: captures all system audio (muting the original),
// runs it through an EQ, and plays it on the current output device.

import SwiftUI
import CoreAudio
import AudioToolbox

// MARK: - DSP

final class EQEngine {
    static let freqs: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let bands = 10
    static let maxCh = 2

    // Raw memory so the real-time thread never touches Swift class storage.
    let coeffs = UnsafeMutablePointer<Double>.allocate(capacity: bands * 5)    // b0 b1 b2 a1 a2
    let state = UnsafeMutablePointer<Double>.allocate(capacity: bands * maxCh * 2)
    let params = UnsafeMutablePointer<Double>.allocate(capacity: 2)             // [preampLinear, enabled]

    init() {
        coeffs.initialize(repeating: 0, count: Self.bands * 5)
        state.initialize(repeating: 0, count: Self.bands * Self.maxCh * 2)
        params[0] = 1; params[1] = 1
        for b in 0..<Self.bands { coeffs[b * 5] = 1 }
    }

    static func design(band: Int, gainDB: Double, sampleRate fs: Double) -> [Double] {
        let f0 = min(freqs[band], fs * 0.45)
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        var b0, b1, b2, a0, a1, a2: Double
        if band == 0 || band == bands - 1 {
            // shelves on the ends
            let S = 1.0
            let alpha = sw / 2 * sqrt((A + 1 / A) * (1 / S - 1) + 2)
            let sq = 2 * sqrt(A) * alpha
            if band == 0 {
                b0 = A * ((A + 1) - (A - 1) * cw + sq)
                b1 = 2 * A * ((A - 1) - (A + 1) * cw)
                b2 = A * ((A + 1) - (A - 1) * cw - sq)
                a0 = (A + 1) + (A - 1) * cw + sq
                a1 = -2 * ((A - 1) + (A + 1) * cw)
                a2 = (A + 1) + (A - 1) * cw - sq
            } else {
                b0 = A * ((A + 1) + (A - 1) * cw + sq)
                b1 = -2 * A * ((A - 1) + (A + 1) * cw)
                b2 = A * ((A + 1) + (A - 1) * cw - sq)
                a0 = (A + 1) - (A - 1) * cw + sq
                a1 = 2 * ((A - 1) - (A + 1) * cw)
                a2 = (A + 1) - (A - 1) * cw - sq
            }
        } else {
            let Q = 1.2
            let alpha = sw / (2 * Q)
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
        }
        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    func update(gains: [Double], preampDB: Double, enabled: Bool, sampleRate: Double) {
        for b in 0..<Self.bands {
            let c = Self.design(band: b, gainDB: gains[b], sampleRate: sampleRate)
            for i in 0..<5 { coeffs[b * 5 + i] = c[i] }
        }
        params[0] = pow(10, preampDB / 20)
        params[1] = enabled ? 1 : 0
    }

    /// Magnitude response in dB at frequency f (for drawing the curve).
    static func responseDB(gains: [Double], preampDB: Double, f: Double, fs: Double = 48000) -> Double {
        let w = 2 * Double.pi * f / fs
        var total = preampDB
        for b in 0..<bands where abs(gains[b]) > 0.001 {
            let c = design(band: b, gainDB: gains[b], sampleRate: fs)
            let nr = c[0] + c[1] * cos(w) + c[2] * cos(2 * w)
            let ni = -(c[1] * sin(w) + c[2] * sin(2 * w))
            let dr = 1 + c[3] * cos(w) + c[4] * cos(2 * w)
            let di = -(c[3] * sin(w) + c[4] * sin(2 * w))
            total += 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
        }
        return total
    }

    @inline(__always) func process(_ x: Double, ch: Int) -> Double {
        if params[1] == 0 { return x }
        var y = x * params[0]
        for b in 0..<Self.bands {
            let c = coeffs + b * 5
            let s = state + (b * Self.maxCh + ch) * 2
            let out = c[0] * y + s[0]
            s[0] = c[1] * y - c[3] * out + s[1]
            s[1] = c[2] * y - c[4] * out
            y = out
        }
        // gentle soft clip above 0.9 to avoid harsh distortion when boosting
        let a = abs(y)
        if a > 0.9 { y = (y < 0 ? -1 : 1) * (0.9 + 0.1 * tanh((a - 0.9) / 0.1)) }
        return y
    }

    func resetState() { state.update(repeating: 0, count: Self.bands * Self.maxCh * 2) }
}

// MARK: - Core Audio helpers

enum CA {
    static func addr(_ sel: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultOutputDevice() -> AudioDeviceID {
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var v: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr, let s = v else { return nil }
        return s.takeRetainedValue() as String
    }

    static func sampleRate(_ dev: AudioDeviceID) -> Double {
        var a = addr(kAudioDevicePropertyNominalSampleRate)
        var sr = Float64(0); var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &sr)
        return sr > 0 ? sr : 48000
    }

    static func ownProcessObject() -> AudioObjectID {
        var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid(); var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a,
                                   UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return obj
    }
}

// MARK: - Routing (tap -> aggregate device -> EQ -> speakers)

final class AudioRouter {
    let engine: EQEngine
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var sampleRate: Double = 48000
    private(set) var deviceName = ""

    init(engine: EQEngine) { self.engine = engine }

    func start() throws {
        stop()
        let outDev = CA.defaultOutputDevice()
        guard let outUID = CA.string(outDev, kAudioDevicePropertyDeviceUID) else {
            throw NSError(domain: "EQ", code: 1, userInfo: [NSLocalizedDescriptionKey: "No output device"])
        }
        deviceName = CA.string(outDev, kAudioObjectPropertyName) ?? "Output"

        // Exclude ourselves so our processed output isn't captured (and muted) again.
        let me = CA.ownProcessObject()
        let exclude: [NSNumber] = me != kAudioObjectUnknown ? [NSNumber(value: me)] : []
        let desc = CATapDescription(__stereoGlobalTapButExcludeProcesses: exclude)
        desc.name = "Equalizer Tap"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .muted
        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { throw NSError(domain: "EQ", code: Int(err),
            userInfo: [NSLocalizedDescriptionKey: "Could not create system audio tap (\(err))"]) }

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Equalizer",
            kAudioAggregateDeviceUIDKey: "local.equalizer.aggregate." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard err == noErr else { stop(); throw NSError(domain: "EQ", code: Int(err),
            userInfo: [NSLocalizedDescriptionKey: "Could not create aggregate device (\(err))"]) }

        sampleRate = CA.sampleRate(aggID)
        engine.resetState()

        let eng = engine
        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inData, _, outData, _ in
            let inp = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let out = UnsafeMutableAudioBufferListPointer(outData)
            for b in out { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }

            // Tap channels are the LAST two input channels of the aggregate.
            var totalIn = 0
            for b in inp { totalIn += Int(b.mNumberChannels) }
            guard totalIn > 0 else { return }

            func locate(_ list: UnsafeMutableAudioBufferListPointer, _ ch: Int)
                -> (UnsafeMutablePointer<Float32>, Int, Int, Int)? {   // ptr, offset, stride, frames
                var c = ch
                for b in list {
                    let n = Int(b.mNumberChannels)
                    if c < n, let d = b.mData {
                        let frames = Int(b.mDataByteSize) / (4 * max(n, 1))
                        return (d.assumingMemoryBound(to: Float32.self), c, n, frames)
                    }
                    c -= n
                }
                return nil
            }

            let inL = locate(inp, max(totalIn - 2, 0))
            let inR = locate(inp, totalIn - 1)
            let outL = locate(out, 0)
            let outR = locate(out, 1)
            guard let iL = inL, let iR = inR, let oL = outL else { return }
            let frames = min(iL.3, iR.3, oL.3)
            for f in 0..<frames {
                let l = eng.process(Double(iL.0[f * iL.2 + iL.1]), ch: 0)
                let r = eng.process(Double(iR.0[f * iR.2 + iR.1]), ch: 1)
                if let oR = outR {
                    oL.0[f * oL.2 + oL.1] = Float32(l)
                    oR.0[f * oR.2 + oR.1] = Float32(r)
                } else {
                    oL.0[f * oL.2 + oL.1] = Float32((l + r) * 0.5)
                }
            }
        }
        guard err == noErr else { stop(); throw NSError(domain: "EQ", code: Int(err),
            userInfo: [NSLocalizedDescriptionKey: "Could not create IO proc (\(err))"]) }
        err = AudioDeviceStart(aggID, procID)
        guard err == noErr else { stop(); throw NSError(domain: "EQ", code: Int(err),
            userInfo: [NSLocalizedDescriptionKey: "Could not start audio (\(err))"]) }
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p) }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil; aggID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown)
    }
}

// MARK: - Model

struct Preset: Identifiable { let name: String; let gains: [Double]; var id: String { name } }

let presets: [Preset] = [
    Preset(name: "Flat",         gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    Preset(name: "Bass Boost",   gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
    Preset(name: "Bass Reducer", gains: [-6, -5, -4, -2, 0, 0, 0, 0, 0, 0]),
    Preset(name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
    Preset(name: "Vocal",        gains: [-2, -2, -1, 1, 3, 4, 3, 1, 0, -1]),
    Preset(name: "Rock",         gains: [5, 4, 2, -1, -2, -1, 1, 3, 4, 5]),
    Preset(name: "Pop",          gains: [-1, 0, 2, 3, 4, 3, 1, 0, -1, -1]),
    Preset(name: "Electronic",   gains: [5, 4, 1, 0, -2, 1, 0, 1, 4, 5]),
    Preset(name: "Loudness",     gains: [6, 4, 0, 0, -2, 0, -1, -3, 3, 1]),
    Preset(name: "Podcast",      gains: [-4, -3, -1, 1, 2, 3, 3, 2, 0, -2]),
]

final class EQModel: ObservableObject {
    @Published var gains: [Double] { didSet { apply() } }
    @Published var preamp: Double { didSet { apply() } }
    @Published var enabled: Bool { didSet { apply() } }
    @Published var status = "Starting…"
    @Published var running = false

    let engine = EQEngine()
    lazy var router = AudioRouter(engine: engine)
    private let d = UserDefaults.standard

    init() {
        gains = (d.array(forKey: "gains") as? [Double]) ?? Array(repeating: 0, count: 10)
        preamp = d.object(forKey: "preamp") as? Double ?? 0
        enabled = d.object(forKey: "enabled") as? Bool ?? true
        listenForDeviceChanges()
        DispatchQueue.main.async { self.restart() }
    }

    func apply() {
        engine.update(gains: gains, preampDB: preamp, enabled: enabled, sampleRate: router.sampleRate)
        d.set(gains, forKey: "gains"); d.set(preamp, forKey: "preamp"); d.set(enabled, forKey: "enabled")
    }

    func restart() {
        do {
            try router.start()
            apply()
            running = true
            status = "Playing through \(router.deviceName) · \(Int(router.sampleRate)) Hz"
        } catch {
            running = false
            status = error.localizedDescription
        }
    }

    func load(_ p: Preset) { gains = p.gains; preamp = autoPreamp(p.gains) }
    func autoPreamp(_ g: [Double]) -> Double { -max(0, (g.max() ?? 0) * 0.5).rounded() }

    private func listenForDeviceChanges() {
        var a = CA.addr(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { [weak self] _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.restart() }
        }
    }
}

// MARK: - UI

struct VSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = -12...12
    var tint: Color = .accentColor

    var body: some View {
        GeometryReader { g in
            let h = g.size.height, w = g.size.width
            let span = range.upperBound - range.lowerBound
            let frac = (value - range.lowerBound) / span
            let y = h * (1 - frac)
            let zeroY = h * (1 - (0 - range.lowerBound) / span)
            ZStack {
                Capsule().fill(Color.primary.opacity(0.12)).frame(width: 6, height: h).position(x: w / 2, y: h / 2)
                Rectangle().fill(tint)
                    .frame(width: 6, height: abs(zeroY - y))
                    .position(x: w / 2, y: (zeroY + y) / 2)
                Rectangle().fill(Color.primary.opacity(0.35)).frame(width: 14, height: 1).position(x: w / 2, y: zeroY)
                Circle().fill(Color.white)
                    .overlay(Circle().stroke(Color.black.opacity(0.15)))
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .frame(width: 18, height: 18).position(x: w / 2, y: y)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let f = 1 - min(max(v.location.y / h, 0), 1)
                value = ((range.lowerBound + f * span) * 2).rounded() / 2
            })
        }
    }
}

struct ResponseCurve: View {
    let gains: [Double]; let preamp: Double; let enabled: Bool
    var body: some View {
        Canvas { ctx, size in
            let minF = log10(20.0), maxF = log10(20000.0)
            func yFor(_ db: Double) -> CGFloat { size.height * (0.5 - db / 36) }
            var grid = Path()
            for db in stride(from: -12.0, through: 12.0, by: 6) {
                grid.move(to: CGPoint(x: 0, y: yFor(db))); grid.addLine(to: CGPoint(x: size.width, y: yFor(db)))
            }
            ctx.stroke(grid, with: .color(.primary.opacity(0.08)), lineWidth: 1)
            var p = Path()
            let n = 200
            for i in 0...n {
                let f = pow(10, minF + (maxF - minF) * Double(i) / Double(n))
                let db = enabled ? EQEngine.responseDB(gains: gains, preampDB: preamp, f: f) : 0
                let pt = CGPoint(x: size.width * CGFloat(i) / CGFloat(n), y: yFor(max(-18, min(18, db))))
                i == 0 ? p.move(to: pt) : p.addLine(to: pt)
            }
            var fill = p
            fill.addLine(to: CGPoint(x: size.width, y: yFor(0)))
            fill.addLine(to: CGPoint(x: 0, y: yFor(0)))
            fill.closeSubpath()
            ctx.fill(fill, with: .color(.accentColor.opacity(0.15)))
            ctx.stroke(p, with: .color(enabled ? .accentColor : .secondary), lineWidth: 2)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var m: EQModel
    let labels = ["32", "64", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Toggle(isOn: $m.enabled) { Text("Equalizer").font(.headline) }
                    .toggleStyle(.switch)
                Spacer()
                Menu("Presets") {
                    ForEach(presets) { p in Button(p.name) { m.load(p) } }
                }
                .frame(width: 110)
                Button("Reset") { m.load(presets[0]) }
            }

            ResponseCurve(gains: m.gains, preamp: m.preamp, enabled: m.enabled)
                .frame(height: 90)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))

            HStack(alignment: .top, spacing: 10) {
                VStack(spacing: 6) {
                    Text(String(format: "%+.1f", m.preamp)).font(.caption.monospacedDigit())
                    VSlider(value: $m.preamp, tint: .orange).frame(width: 28, height: 180)
                    Text("PRE").font(.caption2.bold()).foregroundStyle(.orange)
                }
                Divider().frame(height: 220)
                ForEach(0..<10, id: \.self) { i in
                    VStack(spacing: 6) {
                        Text(String(format: "%+.1f", m.gains[i])).font(.caption.monospacedDigit())
                        VSlider(value: Binding(get: { m.gains[i] }, set: { m.gains[i] = $0 }))
                            .frame(width: 28, height: 180)
                        Text(labels[i]).font(.caption2.bold()).foregroundStyle(.secondary)
                    }
                }
            }
            .opacity(m.enabled ? 1 : 0.5)

            HStack {
                Circle().fill(m.running ? .green : .red).frame(width: 8, height: 8)
                Text(m.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !m.running { Button("Retry") { m.restart() } }
            }
        }
        .padding(18)
        .frame(width: 470)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct EqualizerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = EQModel()

    var body: some Scene {
        Window("Equalizer", id: "main") {
            ContentView().environmentObject(model)
        }
        .windowResizability(.contentSize)

        MenuBarExtra("Equalizer", systemImage: "slider.vertical.3") {
            Toggle("Equalizer On", isOn: $model.enabled)
            Divider()
            ForEach(presets) { p in Button(p.name) { model.load(p) } }
            Divider()
            OpenWindowButton()
            Button("Quit Equalizer") { model.router.stop(); NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
    }
}

struct OpenWindowButton: View {
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button("Show Equalizer…") { NSApp.activate(ignoringOtherApps: true); openWindow(id: "main") }
    }
}

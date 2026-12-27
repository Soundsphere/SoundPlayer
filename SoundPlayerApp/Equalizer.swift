import Foundation
import AVFoundation
import MediaToolbox
import os

// MARK: - Presets

enum EQPreset: String, CaseIterable, Identifiable, Sendable {
    case flat
    case bassBoost

    var id: Self { self }

    var title: String {
        switch self {
        case .flat: return "Flat"
        case .bassBoost: return "Bass Boost"
        }
    }
}

/// The bass boost curve, modelled on Apple Music's "Bass Booster" preset:
/// the target level (dB) at the graphic-EQ centre frequencies.
enum BassBoostCurve {
    static let target: [(frequency: Double, gainDB: Double)] = [
        (32, 5.5), (64, 4.3), (125, 3.5), (250, 2.5), (500, 1.3), (1000, 0),
    ]
    /// Bandwidth of each peaking filter: about one octave.
    static let q = 1.41

    /// Filter gains such that the *combined* response hits `target` at each
    /// centre frequency. Neighbouring bands overlap and add up, so using the
    /// target values directly would boost too much; this corrects for that.
    static func solvedGains(sampleRate: Double) -> [Double] {
        var gains = target.map(\.gainDB)
        for _ in 0..<60 {
            let filters = zip(target, gains).map {
                Biquad.peaking(frequency: $0.0.frequency, gainDB: $0.1, q: q, sampleRate: sampleRate)
            }
            for (i, point) in target.enumerated() {
                let measured = filters.reduce(0) { $0 + $1.gainDB(at: point.frequency, sampleRate: sampleRate) }
                gains[i] += 0.7 * (point.gainDB - measured)
            }
        }
        return gains
    }
}

// MARK: - Biquad filter

/// Normalised biquad coefficients (a0 = 1), RBJ "Audio EQ Cookbook" peaking filter.
struct Biquad: Sendable {
    var b0, b1, b2, a1, a2: Double

    static func peaking(frequency: Double, gainDB: Double, q: Double, sampleRate: Double) -> Biquad {
        let a = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosW0 = cos(w0)
        let a0 = 1 + alpha / a
        return Biquad(
            b0: (1 + alpha * a) / a0,
            b1: (-2 * cosW0) / a0,
            b2: (1 - alpha * a) / a0,
            a1: (-2 * cosW0) / a0,
            a2: (1 - alpha / a) / a0
        )
    }

    /// Magnitude response in dB at `frequency`.
    func gainDB(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        // H(e^jw) = (b0 + b1 e^-jw + b2 e^-2jw) / (1 + a1 e^-jw + a2 e^-2jw)
        let numRe = b0 + b1 * cos(w) + b2 * cos(2 * w)
        let numIm = -(b1 * sin(w) + b2 * sin(2 * w))
        let denRe = 1 + a1 * cos(w) + a2 * cos(2 * w)
        let denIm = -(a1 * sin(w) + a2 * sin(2 * w))
        let magnitude = sqrt((numRe * numRe + numIm * numIm) / (denRe * denRe + denIm * denIm))
        return 20 * log10(magnitude)
    }
}

// MARK: - Shared setting

/// The current preset, readable from the real-time audio thread.
/// The audio thread only *tries* the lock and never waits; if the lock is
/// busy (the setting is being changed at that very moment) it keeps the
/// previous value for one more buffer.
final class EqualizerControl: Sendable {
    static let shared = EqualizerControl()

    private let state = OSAllocatedUnfairLock(initialState: EQPreset.flat)

    func set(_ preset: EQPreset) {
        state.withLock { $0 = preset }
    }

    /// Non-blocking read for the audio thread.
    func currentIfAvailable() -> EQPreset? {
        state.withLockIfAvailable { $0 }
    }
}

// MARK: - Per-item processing

/// DSP state for one player item's audio tap.
///
/// The bass filters always run; the output is a crossfade between the
/// unprocessed ("dry") and filtered ("wet") signal. Switching presets moves
/// the crossfade over ~60 ms instead of jumping, so toggling never clicks.
final class EqualizerProcessor: @unchecked Sendable {
    static let maxChannels = 8
    private static let fadeSeconds = 0.06

    private var isSupportedFormat = false
    private var bandCount = 0
    /// bandCount × 5 coefficients (b0, b1, b2, a1, a2)
    private var coefficients: UnsafeMutablePointer<Double>?
    /// maxChannels × bandCount × 4 (x1, x2, y1, y2)
    private var history: UnsafeMutablePointer<Double>?
    /// 0 = flat (dry), 1 = bass boost (wet)
    private var mix: Double = 0
    private var target: Double = 0
    private var fadeStep: Double = 1

    deinit { release() }

    /// Called before audio flows (not on the real-time path): set up filters
    /// for the stream's sample rate and start at the current preset, without a fade.
    func prepare(format: AudioStreamBasicDescription) {
        release()
        let flags = format.mFormatFlags
        isSupportedFormat = format.mFormatID == kAudioFormatLinearPCM
            && flags & kAudioFormatFlagIsFloat != 0
            && format.mBitsPerChannel == 32
        let sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 44_100

        let gains = BassBoostCurve.solvedGains(sampleRate: sampleRate)
        let filters = zip(BassBoostCurve.target, gains).map {
            Biquad.peaking(frequency: $0.0.frequency, gainDB: $0.1, q: BassBoostCurve.q, sampleRate: sampleRate)
        }
        bandCount = filters.count
        let coefficients = UnsafeMutablePointer<Double>.allocate(capacity: bandCount * 5)
        for (b, f) in filters.enumerated() {
            (coefficients + b * 5).initialize(from: [f.b0, f.b1, f.b2, f.a1, f.a2], count: 5)
        }
        self.coefficients = coefficients
        let historyCount = Self.maxChannels * bandCount * 4
        history = UnsafeMutablePointer<Double>.allocate(capacity: historyCount)
        history?.initialize(repeating: 0, count: historyCount)

        fadeStep = 1 / (Self.fadeSeconds * sampleRate)
        target = EqualizerControl.shared.currentIfAvailable() == .bassBoost ? 1 : 0
        mix = target
    }

    func release() {
        coefficients?.deallocate()
        history?.deallocate()
        coefficients = nil
        history = nil
        bandCount = 0
    }

    /// Real-time audio thread: no allocation, no locks that can block.
    func process(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        if let preset = EqualizerControl.shared.currentIfAvailable() {
            target = preset == .bassBoost ? 1 : 0
        }
        guard isSupportedFormat, bandCount > 0, let coefficients, let history else { return }

        let startMix = mix
        var endMix = mix
        var channel = 0
        for buffer in buffers {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let stride = max(1, Int(buffer.mNumberChannels))
            for offset in 0..<stride {
                defer { channel += 1 }
                guard channel < Self.maxChannels else { continue }
                let state = history + channel * bandCount * 4
                var m = startMix
                var index = offset
                for _ in 0..<frames {
                    let dry = Double(data[index])
                    var y = dry
                    for b in 0..<bandCount {
                        let c = coefficients + b * 5
                        let s = state + b * 4
                        let x = y
                        y = c[0] * x + c[1] * s[0] + c[2] * s[1] - c[3] * s[2] - c[4] * s[3]
                        s[1] = s[0]; s[0] = x
                        s[3] = s[2]; s[2] = y
                    }
                    if m < target { m = min(target, m + fadeStep) } else if m > target { m = max(target, m - fadeStep) }
                    data[index] = Float(dry + m * (y - dry))
                    index += stride
                }
                endMix = m
            }
        }
        mix = endMix
    }
}

// MARK: - Attaching to player items

enum EqualizerTap {
    /// Route an item's audio through a new equalizer tap. The tap is always
    /// installed; the Flat preset simply passes audio through unchanged.
    @MainActor
    static func attach(to item: AVPlayerItem) {
        let asset = item.asset
        Task { @MainActor in
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let tap = makeTap() else { return }
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.audioTapProcessor = tap
            let audioMix = AVMutableAudioMix()
            audioMix.inputParameters = [parameters]
            item.audioMix = audioMix
        }
    }

    static func makeTap() -> MTAudioProcessingTap? {
        let processor = Unmanaged.passRetained(EqualizerProcessor())
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: processor.toOpaque(),
            init: tapInit,
            finalize: tapFinalize,
            prepare: tapPrepare,
            unprepare: tapUnprepare,
            process: tapProcess
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap
        )
        guard status == noErr, let tap else {
            processor.release()
            return nil
        }
        return tap
    }

    private static func processor(_ tap: MTAudioProcessingTap) -> EqualizerProcessor {
        Unmanaged<EqualizerProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    // C callbacks (no captures). The processor's retain from makeTap() is
    // handed to the tap's storage and released in finalize.

    private static let tapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, storageOut in
        storageOut.pointee = clientInfo
    }

    private static let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
        Unmanaged<EqualizerProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
    }

    private static let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, format in
        processor(tap).prepare(format: format.pointee)
    }

    private static let tapUnprepare: MTAudioProcessingTapUnprepareCallback = { tap in
        processor(tap).release()
    }

    private static let tapProcess: MTAudioProcessingTapProcessCallback = { tap, frameCount, _, bufferList, frameCountOut, flagsOut in
        let status = MTAudioProcessingTapGetSourceAudio(tap, frameCount, bufferList, flagsOut, nil, frameCountOut)
        guard status == noErr else { return }
        processor(tap).process(UnsafeMutableAudioBufferListPointer(bufferList), frames: Int(frameCountOut.pointee))
    }
}

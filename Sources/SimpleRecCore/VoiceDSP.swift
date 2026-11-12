import Foundation

/// Mono, 48 kHz BS.1770 K weighting and 400 ms gates with 75% overlap.
/// Coefficients: ITU-R BS.1770-5, Annex 1, tables 1 and 2.
/// Only one energy value per 100 ms is retained, never the recording's samples.
struct VoiceLoudnessMeter {
    private var shelf = VoiceBiquad(b0: 1.53512485958697, b1: -2.69169618940638,
                                    b2: 1.19839281085285, a1: -1.69065929318241, a2: 0.73248077421585)
    private var highPass = VoiceBiquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
    private var windows = [Double](repeating: 0, count: 4)
    private var blocks: [Double] = []
    private var windowCount = 0
    private var windowEnergy = 0.0
    private var totalEnergy = 0.0
    private(set) var sampleCount = 0

    mutating func append(_ samples: [Float]) {
        for sample in samples {
            let weighted = highPass.process(shelf.process(Double(sample)))
            let energy = weighted * weighted
            windowEnergy += energy; totalEnergy += energy; sampleCount += 1
            if sampleCount % 4_800 == 0 {
                windows[windowCount % 4] = windowEnergy
                windowEnergy = 0; windowCount += 1
                if windowCount >= 4 { blocks.append(windows.reduce(0, +) / 19_200) }
            }
        }
    }

    var integrated: Double {
        // Short takes have no full gating block; use their complete measured energy.
        let energies = blocks.isEmpty && sampleCount > 0 ? [totalEnergy / Double(sampleCount)] : blocks
        let absoluteGate = pow(10, (-70 + 0.691) / 10)
        let audible = energies.filter { $0 > absoluteGate }
        guard !audible.isEmpty else { return -.infinity }
        let relativeGate = audible.reduce(0, +) / Double(audible.count) * 0.1
        let gated = audible.filter { $0 > relativeGate }
        guard !gated.isEmpty else { return -.infinity }
        return -0.691 + 10 * log10(gated.reduce(0, +) / Double(gated.count))
    }
}

private struct VoiceBiquad {
    let b0, b1, b2, a1, a2: Double
    private var z1 = 0.0, z2 = 0.0
    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }
    mutating func process(_ input: Double) -> Double {
        let output = b0 * input + z1
        z1 = b1 * input - a1 * output + z2
        z2 = b2 * input - a2 * output
        return output
    }
}

/// Feed-forward soft-knee speech compressor. Gain is measured for the whole take;
/// there is no automatic gain riding that turns up the room noise during pauses.
struct VoiceCompressor {
    let inputGain: Double
    var bypass = false
    private var envelope = 0.0
    private var reduction = 0.0
    private let attack = exp(-1 / (0.008 * 48_000))
    private let release = exp(-1 / (0.160 * 48_000))

    init(gainDB: Double, bypass: Bool = false) {
        inputGain = pow(10, gainDB / 20); self.bypass = bypass
    }
    mutating func process(_ samples: [Float]) -> [Float] {
        samples.map { sample in
            let input = Double(sample) * inputGain
            if bypass { return Float(input) }
            let level = abs(input)
            let coefficient = level > envelope ? attack : release
            envelope = coefficient * envelope + (1 - coefficient) * level
            let over = 20 * log10(max(envelope, 1e-12)) + 18 // threshold −18 dBFS
            let desired: Double
            if over < -3 { desired = 0 }
            else if over > 3 { desired = over * (1 - 1 / 2.5) }
            else { desired = (over + 3) * (over + 3) / 12 * (1 - 1 / 2.5) }
            let smoothing = desired > reduction ? attack : release
            reduction = smoothing * reduction + (1 - smoothing) * desired
            return Float(input * pow(10, -reduction / 20))
        }
    }
}

/// Offline lookahead: future samples are read ahead, so no samples or timestamps
/// are shifted. A monotonic deque makes peak detection linear in recording length.
struct VoiceLimiter {
    static let lookahead = 240 // 5 ms at 48 kHz
    static let ceiling = pow(10.0, -2.0 / 20)
    private var gain = 1.0
    private let attack = exp(-1 / (0.0005 * 48_000))
    private let release = exp(-1 / (0.080 * 48_000))

    mutating func process(_ samples: [Float], future: [Float]) -> [Float] {
        let input = samples + future.prefix(Self.lookahead)
        var queue = [Int](repeating: 0, count: input.count)
        var head = 0, tail = 0, added = 0
        var output = samples
        for i in samples.indices {
            let end = min(input.count - 1, i + Self.lookahead)
            while added <= end {
                while tail > head && abs(input[queue[tail - 1]]) <= abs(input[added]) { tail -= 1 }
                queue[tail] = added; tail += 1; added += 1
            }
            while head < tail && queue[head] < i { head += 1 }
            let peak = Double(abs(input[queue[head]]))
            let desired = min(1, Self.ceiling / max(peak, 1e-12))
            let coefficient = desired < gain ? attack : release
            gain = coefficient * gain + (1 - coefficient) * desired
            // Covers a transient at the very first sample, where no pre-roll exists.
            gain = min(gain, Self.ceiling / max(Double(abs(input[i])), 1e-12))
            output[i] = Float(Double(input[i]) * gain)
        }
        return output
    }
}

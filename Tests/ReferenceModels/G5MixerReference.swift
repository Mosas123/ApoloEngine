import Foundation

// R5 reference-only Swift mirror of the normalized mixer. No renderer,
// decoder, or production DSP is touched. Mirrors g5_mixer_reference.py for the
// gain curve, mix and explicit channel maps. True-peak/limiter Swift parity is
// tracked separately.

enum G5MixerReference {
    static let sampleRate = 48_000

    static func normalizedGains(
        progress: Double,
        correlation: Double,
        epsilon: Double = 1e-12
    ) -> (a: Double, b: Double)? {
        guard progress >= 0, progress <= 1,
              correlation >= -1, correlation <= 1,
              epsilon > 0 else { return nil }
        let a = cos((Double.pi / 2) * progress)
        let b = sin((Double.pi / 2) * progress)
        let denominator = sqrt(max(a * a + b * b + 2 * correlation * a * b, epsilon))
        guard denominator > 0 else { return nil }
        return (a / denominator, b / denominator)
    }

    static func channelMap(
        _ samples: [Double],
        from: String,
        to: String
    ) -> [Double]? {
        if from == to { return samples }
        if from == "mono", to == "stereo" {
            let gain = 1.0 / sqrt(2.0)
            var out = [Double](repeating: 0, count: samples.count * 2)
            for (index, value) in samples.enumerated() {
                out[2 * index] = value * gain
                out[2 * index + 1] = value * gain
            }
            return out
        }
        if from == "stereo", to == "mono" {
            guard samples.count % 2 == 0 else { return nil }
            return stride(from: 0, to: samples.count, by: 2).map {
                (samples[$0] + samples[$0 + 1]) * 0.5
            }
        }
        return nil
    }

    static func mix(
        a: [Double],
        b: [Double],
        progress: Double,
        correlation: Double,
        polarityB: Double = 1
    ) -> [Double]? {
        guard a.count == b.count,
              let gains = normalizedGains(
                  progress: progress,
                  correlation: correlation
              ) else { return nil }
        return zip(a, b).map { gains.a * $0 + gains.b * polarityB * $1 }
    }

    // MARK: - True peak and envelope limiter (Swift mirror; execution pending R6 lab)

    static let truePeakOversample = 4
    static let truePeakTaps = 32

    private static func sinc(_ x: Double) -> Double {
        if abs(x) < 1e-12 { return 1 }
        return sin(Double.pi * x) / (Double.pi * x)
    }

    private static let phaseFilters: [[Double]] = {
        let half = truePeakTaps / 2
        var filters: [[Double]] = []
        for phase in 1 ..< truePeakOversample {
            let fraction = Double(phase) / Double(truePeakOversample)
            var taps = [Double](repeating: 0, count: truePeakTaps)
            for k in 0 ..< truePeakTaps {
                let x = Double(k - half) - fraction
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(k) / Double(truePeakTaps - 1))
                taps[k] = sinc(x) * window
            }
            let total = taps.reduce(0, +)
            filters.append(taps.map { $0 / total })
        }
        return filters
    }()

    static func truePeak(_ samples: [Double]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var peak = samples.map { abs($0) }.max() ?? 0
        let half = truePeakTaps / 2
        let count = samples.count
        for taps in phaseFilters {
            for index in 0 ..< count {
                var acc = 0.0
                for (k, tap) in taps.enumerated() {
                    let source = index + k - half
                    if source >= 0, source < count {
                        acc += samples[source] * tap
                    }
                }
                peak = max(peak, abs(acc))
            }
        }
        return peak
    }

    static func truePeakDB(_ samples: [Double]) -> Double {
        let peak = max(truePeak(samples), 1e-12)
        return 20 * log10(peak)
    }

    static func envelopeLimiter(
        _ samples: [Double],
        targetDB: Double = -1.0,
        attackMs: Double = 5.0,
        releaseMs: Double = 50.0,
        block: Int = 64,
        lookaheadBlocks: Int = 1
    ) -> (samples: [Double], reductionDB: Double) {
        guard !samples.isEmpty else { return ([], 0) }
        let count = samples.count
        let blocks = (count + block - 1) / block
        let target = pow(10.0, targetDB / 20.0)
        var desired = [Double](repeating: 1, count: blocks)
        for b in 0 ..< blocks {
            let start = b * block
            let end = min(count, start + block)
            let peak = truePeak(Array(samples[start ..< end]))
            if peak > target { desired[b] = target / peak }
        }
        let attack = exp(-1.0 / max(1.0, attackMs * Double(sampleRate) / 1000.0))
        let release = exp(-1.0 / max(1.0, releaseMs * Double(sampleRate) / 1000.0))
        var gains = [Double](repeating: 1, count: count)
        var gain = 1.0
        var maxReduction = 0.0
        for index in 0 ..< count {
            let look = min(blocks - 1, index / block + lookaheadBlocks)
            let targetGain = desired[look]
            let coefficient = targetGain < gain ? attack : release
            gain = coefficient * gain + (1 - coefficient) * targetGain
            gains[index] = gain
            maxReduction = max(maxReduction, 1 - gain)
        }
        var limited = samples.enumerated().map { $0.element * gains[$0.offset] }
        let finalTP = truePeakDB(limited)
        if finalTP > targetDB + 0.1 {
            let trimDB = targetDB - finalTP
            let trim = pow(10.0, trimDB / 20.0)
            limited = limited.map { $0 * trim }
            maxReduction = 1 - (1 - maxReduction) * trim
        }
        let reduction = maxReduction > 0 ? -20 * log10(max(1 - maxReduction, 1e-12)) : 0
        return (limited, reduction)
    }

    static func processTransition(
        a: [Double],
        b: [Double],
        progress: Double,
        correlation: Double,
        perTrackGainADB: Double = 0,
        perTrackGainBDB: Double = 0,
        polarityB: Double = 1
    ) -> [Double]? {
        let ga = pow(10.0, perTrackGainADB / 20.0)
        let gb = pow(10.0, perTrackGainBDB / 20.0)
        guard let mixed = mix(
            a: a.map { $0 * ga },
            b: b.map { $0 * gb },
            progress: progress,
            correlation: correlation,
            polarityB: polarityB
        ) else { return nil }
        return envelopeLimiter(mixed).samples
    }
}


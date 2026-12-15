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
}

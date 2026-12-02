import Foundation

// Diagnostic only. Compile the unchanged production AudioProcessing.swift
// directly; no FFmpeg, renderer, DAC or official true-peak conformance claim.
@main struct G0InterSampleAudit {
    struct Profile {
        let name: String
        let cycle: [Float]
        let gain: Double
        let limiter: Bool
        let expectedSample: Double
        let expectedPeak: Double
    }
    static func check(_ condition: Bool, _ message: String) {
        guard condition else {
            print("G0_DSP_INTERSAMPLE_ERROR \(message)")
            exit(1)
        }
    }
    static func main() {
        let block = Int(ProcessInfo.processInfo.environment["BLOCK"] ?? "") ?? 0
        check(block == 1 || block == 2, "invalid block")
        let ceiling = pow(10.0, -1.0 / 20.0)
        func symmetric(_ a: Float) -> [Float] { [a, a, -a, -a] }
        let profiles = [
            Profile(name:"AlignedSafe", cycle:[0.5,0,-0.5,0], gain:0, limiter:true, expectedSample:0.5, expectedPeak:0.5),
            Profile(name:"BetweenSafe", cycle:symmetric(0.6), gain:0, limiter:true, expectedSample:0.6, expectedPeak:0.6*sqrt(2.0)),
            Profile(name:"AboveCeiling", cycle:symmetric(0.7), gain:0, limiter:true, expectedSample:0.7, expectedPeak:0.7*sqrt(2.0)),
            Profile(name:"AboveFullScale", cycle:symmetric(0.85), gain:0, limiter:true, expectedSample:0.85, expectedPeak:0.85*sqrt(2.0)),
            Profile(name:"EngagedLimiter", cycle:symmetric(1.2), gain:0, limiter:true, expectedSample:ceiling, expectedPeak:ceiling*sqrt(2.0)),
            Profile(name:"GainAboveFullScale", cycle:symmetric(0.425), gain:20*log10(2.0), limiter:true, expectedSample:0.85, expectedPeak:0.85*sqrt(2.0))
        ]
        let rates = [44100,48000,96000,192000]
        let orderedRates = block == 1 ? rates : Array(rates.reversed())
        let orderedProfiles = block == 1 ? profiles : Array(profiles.reversed())
        var cases = 0, aboveCeiling = 0, aboveFullScale = 0
        let n = 4096
        for rate in orderedRates {
            for p in orderedProfiles {
                let chain = AudioProcessingChain(sampleRate:Double(rate), channels:2,
                    settings:.flat, limiterEnabled:p.limiter, trackGainDB:p.gain)
                var pcm = [Float](repeating:0, count:n*2)
                for i in 0..<n { pcm[2*i] = p.cycle[i%4] }
                let sizes = [1,7,31,127,509,1024]
                var cursor = 0, index = 0
                while cursor < n {
                    let count = min(sizes[index%sizes.count], n-cursor)
                    pcm.withUnsafeMutableBufferPointer {
                        chain.process(interleaved:$0.baseAddress!.advanced(by:cursor*2),frames:count)
                    }
                    cursor += count
                    index += 1
                }
                let key = "\(rate)/\(p.name)"
                check(pcm.allSatisfy { $0.isFinite }, "\(key) nonfinite")
                check((0..<n).allSatisfy { pcm[2*$0+1] == 0 }, "\(key) silent channel")
                let c = (0..<4).map { Double(pcm[2*(n-4+$0)]) }
                // For an exactly periodic four-sample sinusoid, the ideal
                // band-limited reconstruction has only the +/- Fs/4 terms.
                // Reject DC, Nyquist and nonperiodic output before using it.
                let dc = (c[0]+c[1]+c[2]+c[3])/4
                let nyquist = (c[0]-c[1]+c[2]-c[3])/4
                let a = (c[0]-c[2])/2, b = (c[1]-c[3])/2
                check(abs(dc)<1e-6 && abs(nyquist)<1e-6, "\(key) harmonic residual")
                let residual = (0..<n).map { abs(Double(pcm[2*$0])-c[$0%4]) }.max() ?? .infinity
                check(residual<1e-6, "\(key) not periodic \(residual)")
                let sample = (0..<n).map { abs(Double(pcm[2*$0])) }.max() ?? .infinity
                let peak = hypot(a,b)
                check(abs(sample-p.expectedSample)<1e-6, "\(key) sample oracle \(sample)")
                check(abs(peak-p.expectedPeak)<2e-6, "\(key) reconstruction oracle \(peak)")
                check(sample<=ceiling+1e-6, "\(key) sample ceiling")
                let crossesCeiling = peak>ceiling+1e-6
                let crossesFull = peak>1.0+1e-6
                if crossesCeiling { aboveCeiling += 1 }
                if crossesFull { aboveFullScale += 1 }
                cases += 1
                print("G0_DSP_INTERSAMPLE_CASE block=\(block) rate=\(rate) profile=\(p.name) sample=\(sample) idealPeak=\(peak) sampleDBFS=\(20*log10(sample)) idealPeakDBFS=\(20*log10(peak)) aboveCeiling=\(crossesCeiling) aboveFullScale=\(crossesFull) residual=\(residual)")
            }
        }
        check(cases == 24 && aboveCeiling == 16 && aboveFullScale == 12, "coverage")
        print("G0_DSP_INTERSAMPLE_SUMMARY block=\(block) cases=\(cases) aboveCeiling=\(aboveCeiling) aboveFullScale=\(aboveFullScale)")
    }
}

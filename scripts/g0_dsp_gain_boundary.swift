import Foundation

// Exercise the actual production chain, not a host simulation. A failure
// of finiteness is recorded as a counterexample, not hidden as a PASS fix.
@main struct G0GainBoundaryAudit {
    struct Profile {
        let name: String
        let preamp: Double
        let track: Double
        let expected: Double? // nil: multiplier overflows Float32
    }
    static func require(_ yes: Bool, _ why: String) {
        if !yes { print("G0_GAIN_ERROR \(why)"); exit(1) }
    }
    static func main() {
        let block = Int(ProcessInfo.processInfo.environment["BLOCK"] ?? "") ?? 0
        require(block == 1 || block == 2, "block")
        let profiles: [Profile] = [
            .init(name:"Unity",preamp:0,track:0,expected:1),
            .init(name:"Combined6",preamp:2,track:4,expected:pow(10,6.0/20)),
            .init(name:"Cancel12",preamp:12,track:-12,expected:1),
            .init(name:"Attenuation24",preamp:0,track:-24,expected:pow(10,-24.0/20)),
            .init(name:"Boost24",preamp:0,track:24,expected:pow(10,24.0/20)),
            .init(name:"HistoricalGain89",preamp:0,track:89.256994,expected:pow(10,89.256994/20)),
            .init(name:"Finite760",preamp:0,track:760,expected:1e38),
            .init(name:"Overflow800",preamp:0,track:800,expected:nil),
            .init(name:"Underflow1000",preamp:0,track:-1000,expected:0),
            .init(name:"NaN",preamp:0,track:.nan,expected:1),
            .init(name:"Infinite",preamp:0,track:.infinity,expected:1),
            .init(name:"SumOverflow",preamp:Double.greatestFiniteMagnitude,track:Double.greatestFiniteMagnitude,expected:1)
        ]
        let ordered = block == 1 ? profiles : Array(profiles.reversed())
        let ceiling = pow(10.0,-1.0/20)
        var cases = 0, nonfiniteCases = 0, overUnityCases = 0, zeroCases = 0
        for p in ordered {
            for limit in (block == 1 ? [false,true] : [true,false]) {
                let settings = EqualizerSettings(preampDB:p.preamp)
                let chain = AudioProcessingChain(sampleRate:48000,channels:2,
                    settings:settings,limiterEnabled:limit,trackGainDB:p.track)
                let updated = AudioProcessingChain(sampleRate:48000,channels:2,
                    settings:.flat,limiterEnabled:limit,trackGainDB:0)
                updated.update(settings:settings,limiterEnabled:limit,trackGainDB:p.track)
                func process(_ dsp: AudioProcessingChain) -> [Float] {
                    var pcm = (0..<32).flatMap { _ in [Float(0.25),Float(0)] }
                    pcm.withUnsafeMutableBufferPointer {
                        dsp.process(interleaved:$0.baseAddress!,frames:32)
                    }
                    return pcm
                }
                let pcm = process(chain), other = process(updated)
                let key = "\(p.name)/\(limit)"
                let finite = pcm.allSatisfy { $0.isFinite }
                let same = zip(pcm,other).allSatisfy {
                    $0.0.bitPattern == $0.1.bitPattern || ($0.0.isNaN && $0.1.isNaN)
                }
                require(same, "\(key) init/update disagreement")
                let nan = pcm.filter { $0.isNaN }.count
                let inf = pcm.filter { $0.isInfinite }.count
                let peak = pcm.filter { $0.isFinite }.map { abs(Double($0)) }.max() ?? 0
                if let g = p.expected {
                    require(finite, "\(key) unexpected nonfinite")
                    let expected = limit ? min(0.25*g,ceiling) : 0.25*g
                    // Float32 multiplier and linked limiter rounding.
                    let tolerance = max(1e-7,abs(expected)*2e-6)
                    for i in 0..<32 {
                        require(abs(Double(pcm[2*i])-expected)<=tolerance, "\(key) gain oracle")
                        require(pcm[2*i+1]==0, "\(key) silent channel")
                    }
                    if limit { require(peak<=ceiling+1e-6, "\(key) sample ceiling") }
                } else {
                    require(!finite, "\(key) expected nonfinite counterexample absent")
                    nonfiniteCases += 1
                }
                if finite && peak>1 { overUnityCases += 1 }
                if finite && peak==0 { zeroCases += 1 }
                cases += 1
                print("G0_GAIN_CASE block=\(block) profile=\(p.name) limiter=\(limit) finite=\(finite) nan=\(nan) inf=\(inf) finitePeak=\(peak) initUpdateEquivalent=\(same)")
            }
        }
        require(cases==24 && nonfiniteCases==2 && overUnityCases==3 && zeroCases==2,"coverage")
        print("G0_GAIN_SUMMARY block=\(block) cases=\(cases) nonfinite=\(nonfiniteCases) overUnity=\(overUnityCases) zero=\(zeroCases)")
    }
}

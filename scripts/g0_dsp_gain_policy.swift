import Foundation

// Diagnostic-only alternatives. Limits are experimental, not product policy.
enum GainPolicy: String, CaseIterable {
    case reject, clamp
    func bounded(_ value: Double, limit: Double) -> Double {
        guard value.isFinite else { return 0 }
        if abs(value) <= limit { return value }
        return self == .reject ? 0 : min(limit,max(-limit,value))
    }
    func settings(_ original: EqualizerSettings, track: Double) -> EqualizerSettings {
        // Retain existing neutral fallback for a nonfinite total, including
        // overflow of the Double sum. Do not infer metadata/user ownership.
        let total = bounded(original.preampDB + track,limit:60)
        let bands = original.bandsDB.prefix(5).map { bounded($0,limit:24) }
        return EqualizerSettings(bandsDB:bands,preampDB:total)
    }
}

@main struct G0GainPolicyAudit {
    struct Profile {
        let name: String
        let input: EqualizerSettings
        let track: Double
        let reject: EqualizerSettings
        let clamp: EqualizerSettings
        let unchanged: Bool
    }
    static func require(_ condition: Bool, _ message: String) {
        guard condition else { print("G0_POLICY_ERROR \(message)"); exit(1) }
    }
    static func flat(_ gain: Double) -> EqualizerSettings { EqualizerSettings(preampDB:gain) }
    static func same(_ a:[Float],_ b:[Float]) -> Bool {
        a.count == b.count && zip(a,b).allSatisfy { $0.0.bitPattern == $0.1.bitPattern }
    }
    static func process(_ chain:AudioProcessingChain,_ source:[Float],planar:Bool) -> [Float] {
        var result=source
        if !planar {
            result.withUnsafeMutableBufferPointer {
                chain.process(interleaved:$0.baseAddress!,frames:$0.count/2)
            }
        } else {
            var left=(0..<source.count/2).map{source[$0*2]}
            var right=(0..<source.count/2).map{source[$0*2+1]}
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    chain.process(planar:[l.baseAddress!,r.baseAddress!],frames:l.count)
                }
            }
            for i in left.indices { result[i*2]=left[i]; result[i*2+1]=right[i] }
        }
        return result
    }
    static func main() {
        let block=Int(ProcessInfo.processInfo.environment["BLOCK"] ?? "") ?? 0
        require(block==1 || block==2,"block")
        var malformed=flat(3)
        malformed.bandsDB=[6,-3]
        let ordinaryEQ=EqualizerSettings(bandsDB:[6,-3,0,2,-1],preampDB:3)
        let profiles:[Profile] = [
            .init(name:"Unity",input:.flat,track:0,reject:.flat,clamp:.flat,unchanged:true),
            .init(name:"Combined6",input:flat(2),track:4,reject:flat(6),clamp:flat(6),unchanged:true),
            .init(name:"Cancel12",input:flat(12),track:-12,reject:.flat,clamp:.flat,unchanged:true),
            .init(name:"OrdinaryEQ",input:ordinaryEQ,track:2,reject:EqualizerSettings(bandsDB:[6,-3,0,2,-1],preampDB:5),clamp:EqualizerSettings(bandsDB:[6,-3,0,2,-1],preampDB:5),unchanged:true),
            .init(name:"Attenuation24",input:.flat,track:-24,reject:flat(-24),clamp:flat(-24),unchanged:true),
            .init(name:"Boost24",input:.flat,track:24,reject:flat(24),clamp:flat(24),unchanged:true),
            .init(name:"Historical89",input:.flat,track:89.256994,reject:.flat,clamp:flat(60),unchanged:false),
            .init(name:"Overflow800",input:.flat,track:800,reject:.flat,clamp:flat(60),unchanged:false),
            .init(name:"Underflow1000",input:.flat,track:-1000,reject:.flat,clamp:flat(-60),unchanged:false),
            .init(name:"NaNTrack",input:flat(2),track:.nan,reject:.flat,clamp:.flat,unchanged:false),
            .init(name:"InfPreamp",input:flat(.infinity),track:4,reject:.flat,clamp:.flat,unchanged:false),
            .init(name:"SumOverflow",input:flat(Double.greatestFiniteMagnitude),track:Double.greatestFiniteMagnitude,reject:.flat,clamp:.flat,unchanged:false),
            .init(name:"NegativeSumOverflow",input:flat(-Double.greatestFiniteMagnitude),track:-Double.greatestFiniteMagnitude,reject:.flat,clamp:.flat,unchanged:false),
            .init(name:"ExtremeEQ",input:EqualizerSettings(bandsDB:[800,-800,6,0,0],preampDB:2),track:2,reject:EqualizerSettings(bandsDB:[0,0,6,0,0],preampDB:4),clamp:EqualizerSettings(bandsDB:[24,-24,6,0,0],preampDB:4),unchanged:false),
            .init(name:"InvalidEQ",input:EqualizerSettings(bandsDB:[.nan,.infinity,-Double.infinity,3,0],preampDB:2),track:2,reject:EqualizerSettings(bandsDB:[0,0,0,3,0],preampDB:4),clamp:EqualizerSettings(bandsDB:[0,0,0,3,0],preampDB:4),unchanged:false),
            .init(name:"ShortBands",input:malformed,track:1,reject:EqualizerSettings(bandsDB:[6,-3,0,0,0],preampDB:4),clamp:EqualizerSettings(bandsDB:[6,-3,0,0,0],preampDB:4),unchanged:false)
        ]
        let indices=block==1 ? Array(profiles.indices) : Array(profiles.indices.reversed())
        let rates:[Double]=[44100,48000,96000,192000]
        let seed=EqualizerSettings(bandsDB:[3,0,-2,0,0],preampDB:1)
        let ceiling=Float(pow(10.0,-1.0/20))
        var cases=0, paths=0, ordinary=0, compared=0, overUnity=0
        for index in indices {
            let p=profiles[index], rate=rates[index%rates.count]
            var source:[Float]=[]
            for i in 0..<257 {
                source.append(Float(0.25*cos(2*Double.pi*1000*Double(i)/rate)))
                source.append(Float(0.125*sin(2*Double.pi*3500*Double(i)/rate)))
            }
            for policy in (block==1 ? GainPolicy.allCases : Array(GainPolicy.allCases.reversed())) {
                let actual=policy.settings(p.input,track:p.track)
                let expected=policy == .reject ? p.reject : p.clamp
                require(actual==expected,"\(p.name) \(policy.rawValue) normalized settings")
                for limiter in (block==1 ? [false,true] : [true,false]) {
                    var peak:Float=0
                    var firstByLayout:[Bool:[Float]]=[:]
                    for update in [false,true] {
                        for planar in [false,true] {
                            func render(_ settings:EqualizerSettings,_ track:Double) -> [Float] {
                                let chain=AudioProcessingChain(sampleRate:rate,channels:2,
                                    settings:update ? seed : settings,limiterEnabled:limiter,trackGainDB:update ? 0 : track)
                                if update {
                                    _=process(chain,source,planar:planar)
                                    chain.update(settings:settings,limiterEnabled:limiter,trackGainDB:track)
                                }
                                return process(chain,source,planar:planar)
                            }
                            let output=render(actual,0)
                            let oracle=render(expected,0)
                            require(output.allSatisfy{$0.isFinite},"\(p.name) nonfinite output")
                            require(same(output,oracle),"\(p.name) normalized oracle mismatch")
                            if p.unchanged {
                                require(same(output,render(p.input,p.track)),"\(p.name) ordinary PCM changed")
                                ordinary += 1
                            }
                            if !planar { firstByLayout[update]=output }
                            else { require(same(output,firstByLayout[update]!),"\(p.name) planar/interleaved mismatch") }
                            if !update && !limiter && actual.bandsDB.allSatisfy({$0==0}) {
                                let factor=Float(pow(10,expected.preampDB/20))
                                require(same(output,source.map{$0*factor}),"\(p.name) flat analytic oracle")
                            }
                            let localPeak=output.map{abs($0)}.max() ?? 0
                            if limiter { require(localPeak<=ceiling+0.00001,"\(p.name) ceiling") }
                            peak=max(peak,localPeak)
                            paths += 1
                            compared += output.count
                        }
                    }
                    if !limiter && peak>1 { overUnity += 1 }
                    cases += 1
                    print("G0_POLICY_CASE block=\(block) profile=\(p.name) policy=\(policy.rawValue) rate=\(Int(rate)) limiter=\(limiter) total=\(actual.preampDB) bands=\(actual.bandsDB.map{String($0)}.joined(separator:",")) peak=\(peak) paths=4 ordinary=\(p.unchanged)")
                }
            }
        }
        require(cases==64 && paths==256 && ordinary==96 && compared==131584,"coverage")
        print("G0_POLICY_SUMMARY block=\(block) cases=\(cases) paths=\(paths) ordinary=\(ordinary) comparedScalars=\(compared) nonfinite=0 limiterOffOverUnity=\(overUnity)")
    }
}

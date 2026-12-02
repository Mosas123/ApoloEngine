import Foundation

// Independent offline meter for diagnostic use only.
// ITU-R BS.1770-5 (2023), Annex 2, pp.18-19: four FIR phases.
// https://www.itu.int/rec/R-REC-BS.1770-5-202311-I
// EBU Tech 3341 v4 (2023), Table 1, cases 15-19: synthetic tone definitions.
// https://tech.ebu.ch/files/live/sites/tech/files/shared/tech/tech3341v4_0.pdf
// No EBU audio files downloaded, copied, played or distributed. Cases 20-23
// not covered here. Meter tolerance is not a limiter compliance specification.
@main struct G0TruePeakReference {
    struct Profile {
        let id:Int
        let period:Int
        let amplitude:Double
        let phase:Double
        let target:Double
    }
    struct Peak {
        let sample:Double
        let interpolated:Double
        var sampleDB:Double { 20*log10(sample) }
        var trueDB:Double { 20*log10(interpolated) }
    }
    // Exact dyadic coefficient numerators / 8192; rows are successive taps,
    // columns are the four phases. Floating point needs no initial attenuation.
    static let half:[[Double]] = [
        [14,-239,-155,-68], [90,240,271,122], [-161,-424,-477,-218],
        [272,730,832,390], [-487,-1364,-1641,-838], [1125,3810,6388,7964]
    ]
    static func require(_ condition:Bool,_ reason:String) {
        guard condition else { print("G0_TRUEPEAK_ERROR \(reason)"); exit(1) }
    }
    static func measure(_ pcm:[Float])->Peak {
        let rows=half + half.reversed().map{Array($0.reversed())}
        let frames=pcm.count/2
        var sample=0.0, reconstructed=0.0
        for ch in 0..<2 {
            for i in 0..<frames { sample=max(sample,abs(Double(pcm[2*i+ch]))) }
            // Full linear convolution including zero-padded startup and tail.
            for i in 0..<(frames+11) {
                for phase in 0..<4 {
                    var sum=0.0
                    for tap in 0..<12 {
                        let j=i-tap
                        if j>=0 && j<frames { sum += Double(pcm[2*j+ch])*rows[tap][phase]/8192 }
                    }
                    reconstructed=max(reconstructed,abs(sum))
                }
            }
        }
        return Peak(sample:sample,interpolated:reconstructed)
    }
    static func signal(_ p:Profile)->[Float] {
        let frames=12000, fade=480
        var result=[Float]()
        result.reserveCapacity(frames*2)
        for i in 0..<frames {
            let taper=min(1.0,min(Double(i)/Double(fade),Double(frames-1-i)/Double(fade)))
            let angle=2*Double.pi*Double(i%p.period)/Double(p.period)+p.phase*Double.pi/180
            let value=Float(p.amplitude*sin(angle)*taper)
            result.append(value);result.append(value)
        }
        return result
    }
    static func render(_ input:[Float],limiter:Bool,gain:Double,split:Bool)->[Float] {
        let chain=AudioProcessingChain(sampleRate:48000,channels:2,settings:.flat,
            limiterEnabled:limiter,trackGainDB:gain)
        let sizes=[1,7,31,127,509,1024]
        let frames=input.count/2
        var pcm=input,cursor=0,index=0
        while cursor<frames {
            let n=split ? min(sizes[index%sizes.count],frames-cursor):frames
            pcm.withUnsafeMutableBufferPointer {
                chain.process(interleaved:$0.baseAddress!.advanced(by:cursor*2),frames:n)
            }
            cursor+=n;index+=1
        }
        return pcm
    }
    static func same(_ a:[Float],_ b:[Float])->Bool {
        a.count==b.count && zip(a,b).allSatisfy{$0.0.bitPattern==$0.1.bitPattern}
    }
    static func main() {
        let block=Int(ProcessInfo.processInfo.environment["BLOCK"] ?? "") ?? 0
        require(block==1 || block==2,"block")
        let profiles:[Profile]=[
            .init(id:15,period:4,amplitude:0.5,phase:0,target:-6),
            .init(id:16,period:4,amplitude:0.5,phase:45,target:-6),
            .init(id:17,period:6,amplitude:0.5,phase:60,target:-6),
            .init(id:18,period:8,amplitude:0.5,phase:67.5,target:-6),
            .init(id:19,period:4,amplitude:1.41,phase:45,target:3)
        ]
        let modes=[("bypass",false,0.0),("limiter",true,0.0),("boost6Limiter",true,6.0)]
        let ordered=block==1 ? profiles:Array(profiles.reversed())
        let orderedModes=block==1 ? modes:Array(modes.reversed())
        var calibrated=0,cases=0,scalars=0,aboveCeiling=0,aboveUnity=0
        for p in ordered {
            let input=signal(p)
            let measured=measure(input)
            let error=measured.trueDB-p.target
            require(error >= -0.4 && error <= 0.2,"reference case \(p.id) outside EBU tolerance \(error)")
            calibrated+=1
            print("G0_TRUEPEAK_CAL block=\(block) vector=\(p.id) rate=48000 targetDBTP=\(p.target) sampleDBFS=\(measured.sampleDB) estimatedDBTP=\(measured.trueDB) errorDB=\(error)")
            for (mode,limiter,gain) in orderedModes {
                let whole=render(input,limiter:limiter,gain:gain,split:false)
                let output=render(input,limiter:limiter,gain:gain,split:true)
                require(same(output,whole),"partition \(p.id)/\(mode)")
                require(output.allSatisfy{$0.isFinite},"nonfinite \(p.id)/\(mode)")
                if !limiter { require(same(input,output),"bypass changed") }
                let peak=measure(output)
                if limiter {
                    require(peak.sample <= pow(10.0,-1.0/20)+1e-6,"sample ceiling")
                    if peak.trueDB > -1 { aboveCeiling+=1 }
                    if peak.trueDB > 0 { aboveUnity+=1 }
                    // Known counterexample from #261, now measured by Annex 2 FIR.
                    if p.id==19 { require(peak.trueDB>0,"expected true peak counterexample absent") }
                }
                cases+=1;scalars+=output.count
                print("G0_TRUEPEAK_CASE block=\(block) vector=\(p.id) mode=\(mode) gainDB=\(gain) sampleDBFS=\(peak.sampleDB) estimatedDBTP=\(peak.trueDB) differenceDB=\(peak.trueDB-peak.sampleDB) partitionExact=true finite=true scalars=\(output.count)")
            }
        }
        require(calibrated==5 && cases==15 && scalars==360000,"coverage")
        print("G0_TRUEPEAK_SUMMARY block=\(block) calibrated=\(calibrated) cases=\(cases) scalars=\(scalars) limiterCases=10 aboveMinusOneDBTP=\(aboveCeiling) aboveZeroDBTP=\(aboveUnity)")
    }
}

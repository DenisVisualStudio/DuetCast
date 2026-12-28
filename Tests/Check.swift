import Foundation
@main struct Test {
 static func main() {
    for hz in [44100,48000,96000,192000] {
        let values = (0..<8192).map{Float($0-4096)/8388608}
        let inter = values.withUnsafeBufferPointer{Samples.pack($0.baseAddress!,$0.baseAddress!+1,4096,2)}
        let l = stride(from:0,to:8192,by:2).map{values[$0]},r = stride(from:1,to:8192,by:2).map{values[$0]}
        let planar = l.withUnsafeBufferPointer{left in r.withUnsafeBufferPointer{right in Samples.pack(left.baseAddress!,right.baseAddress!,4096,1)}}
        precondition(inter == planar)
        let wire = packet(0,1,Double(hz))+inter
        let out = Data(wire.dropFirst(17))
        out.withUnsafeBytes{raw in for i in values.indices {precondition(Samples.sample(raw,i).bitPattern == values[i].bitPattern)}}
        print(hz,"8192 samples match")
    }
    let id = "1234567890123456789012"
    precondition(Transport.uri("https://open.spotify.com/track/"+id+"?si=x") == "spotify:track:"+id)
    precondition(Transport.uri("https://example.com/track/"+id) == nil)
    for c in Transport.allCases { precondition(Transport(rawValue:packet(c.rawValue)[0]) == c) }
   
    precondition(Transport.suite("com.apple.finder") == nil)
    var clock = Clock()
    for i in 0..<100 { let t = Double(i), rtt = i % 7 == 0 ? 0.002 : 0.05; clock.add(sent:t,received:t+rtt,remote:t+rtt/2-5-Double(i)*0.000005) }
    precondition(abs(clock.offset!-(5+0.000005*98)) < 0.001)   // 时钟慢慢走散也要跟得上
    let sig = Invite.sign(Data(repeating:7,count:32),"n","a")
    precondition(sig != Invite.sign(Data(repeating:7,count:32),"m","a") && sig != Invite.sign(Data(repeating:8,count:32),"n","a"))
    print("Commands and URI validation OK")
 }
}

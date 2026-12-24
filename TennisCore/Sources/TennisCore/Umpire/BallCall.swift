import Foundation

/// 單一拍的判定。球一落地（或掛網）就產生，不必等到死球；之後有新證據時會更新。
public struct BallCall: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable { case good, out, net, netCord }

    public var id: Int
    /// 落地或碰網的時間。
    public var time: Double
    public var hitter: CourtSide
    public var isServe: Bool
    public var kind: Kind
    /// 標示的位置：落點，或掛網時球碰到網子的地方；沒看到球時為 nil。
    public var point: Vec3?
    /// 推算的落點；掛網時沒有意義，為 nil。
    public var landing: LineCall?
    /// 把握不足，只是目前最可能的結果。
    public var isGuess: Bool
    /// 這一分的第幾發；不是發球時為 nil。
    public var attempt: Int?
    /// 屬於一次認出發球的來回。否則只顯示判定，不影響比分。
    public var counts: Bool

    public init(id: Int, time: Double, hitter: CourtSide, isServe: Bool, kind: Kind, point: Vec3?, landing: LineCall?, isGuess: Bool, counts: Bool, attempt: Int? = nil) {
        self.id = id; self.time = time; self.hitter = hitter; self.isServe = isServe
        self.kind = kind; self.point = point; self.landing = landing; self.isGuess = isGuess; self.counts = counts
        self.attempt = attempt
    }

    /// 依計分採用的結果改寫，讓畫面上的判定與比分一致；改寫過的一律標為推測。
    mutating func settle(as k: Kind) {
        if kind != k { kind = k; isGuess = true }
    }
}

/// 目前這次發球的狀況：誰發、第幾發、進行到哪裡、判定如何。
public struct ServeStatus: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case waiting
        /// 已經發出，落點還沒判定。
        case inFlight
        case called(BallCall)
    }

    public var name: String
    public var attempt: Int
    public var stage: Stage
}

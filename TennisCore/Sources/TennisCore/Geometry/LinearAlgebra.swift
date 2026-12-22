import Foundation

public struct Vec2: Codable, Hashable, Sendable {
    public var x: Double, y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    public var length: Double { (x * x + y * y).squareRoot() }
    public static func + (a: Vec2, b: Vec2) -> Vec2 { Vec2(a.x + b.x, a.y + b.y) }
    public static func - (a: Vec2, b: Vec2) -> Vec2 { Vec2(a.x - b.x, a.y - b.y) }
    public static func * (a: Vec2, s: Double) -> Vec2 { Vec2(a.x * s, a.y * s) }
    public func dot(_ b: Vec2) -> Double { x * b.x + y * b.y }
}

public struct Vec3: Codable, Hashable, Sendable {
    public var x: Double, y: Double, z: Double
    public init(_ x: Double, _ y: Double, _ z: Double) { self.x = x; self.y = y; self.z = z }
    public var length: Double { dot(self).squareRoot() }
    public var horizontal: Vec2 { Vec2(x, y) }
    public static func + (a: Vec3, b: Vec3) -> Vec3 { Vec3(a.x + b.x, a.y + b.y, a.z + b.z) }
    public static func - (a: Vec3, b: Vec3) -> Vec3 { Vec3(a.x - b.x, a.y - b.y, a.z - b.z) }
    public static func * (a: Vec3, s: Double) -> Vec3 { Vec3(a.x * s, a.y * s, a.z * s) }
    public func dot(_ b: Vec3) -> Double { x * b.x + y * b.y + z * b.z }
    public func cross(_ b: Vec3) -> Vec3 {
        Vec3(y * b.z - z * b.y, z * b.x - x * b.z, x * b.y - y * b.x)
    }
}

/// 小型稠密正規方程式：累加 JᵀWJ 與 JᵀWr，最多十來個未知數。
struct NormalEquations {
    let n: Int
    var ata: [Double]
    var atb: [Double]

    init(_ n: Int) {
        self.n = n
        ata = Array(repeating: 0, count: n * n)
        atb = Array(repeating: 0, count: n)
    }

    mutating func add(row: [Double], rhs: Double, weight: Double = 1) {
        for i in 0..<n where row[i] != 0 {
            let wi = weight * row[i]
            for j in 0..<n { ata[i * n + j] += wi * row[j] }
            atb[i] += wi * rhs
        }
    }

    func solve(damping: Double = 0) -> [Double]? {
        var a = ata
        if damping > 0 { for i in 0..<n { a[i * n + i] *= 1 + damping } }
        return Self.gauss(a, n, atb.map { [$0] })?.map { $0[0] }
    }

    func inverse() -> [Double]? {
        let identity = (0..<n).map { i in (0..<n).map { $0 == i ? 1.0 : 0.0 } }
        return Self.gauss(ata, n, identity)?.flatMap { $0 }
    }

    /// 先做對角縮放再以部分主元消去，避免不同單位的未知數造成誤判奇異。
    private static func gauss(_ input: [Double], _ n: Int, _ rhs: [[Double]]) -> [[Double]]? {
        var scale = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let d = input[i * n + i]
            guard d > 0, d.isFinite else { return nil }
            scale[i] = 1 / d.squareRoot()
        }
        var a = input
        var b = rhs
        for i in 0..<n {
            for j in 0..<n { a[i * n + j] *= scale[i] * scale[j] }
            for k in b[i].indices { b[i][k] *= scale[i] }
        }
        for c in 0..<n {
            var p = c
            for r in (c + 1)..<max(n, c + 1) where abs(a[r * n + c]) > abs(a[p * n + c]) { p = r }
            guard abs(a[p * n + c]) > 1e-13 else { return nil }
            if p != c {
                for j in 0..<n { a.swapAt(p * n + j, c * n + j) }
                b.swapAt(p, c)
            }
            for r in 0..<n where r != c {
                let f = a[r * n + c] / a[c * n + c]
                if f == 0 { continue }
                for j in c..<n { a[r * n + j] -= f * a[c * n + j] }
                for k in b[r].indices { b[r][k] -= f * b[c][k] }
            }
        }
        for i in 0..<n {
            for k in b[i].indices { b[i][k] = b[i][k] / a[i * n + i] * scale[i] }
        }
        return b
    }
}

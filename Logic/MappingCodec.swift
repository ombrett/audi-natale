import Foundation

/// Codifica binaria degli indici LED per la mappatura con fotocamera.
///
/// Ogni LED riceve il codice `indice + 1` (lo 0, "sempre spento", non viene usato).
/// Per ogni bit si mostrano due fotogrammi complementari: il bit si decide confrontando la
/// luminosità del punto nei due fotogrammi, senza soglie assolute (robusto a riflessi e luce
/// ambiente). Due fotogrammi di riferimento (tutto spento, tutto acceso) servono a trovare i punti.
/// Per 200 LED: 8 bit → 2 + 16 = 18 fotogrammi. Non bastano 8 foto: servono i complementari.
///
/// Codifica "rapida" (sparse): ogni indice riceve una parola con esattamente `weight` fotogrammi accesi su
/// `words` (codice a peso costante). Basta il riferimento spento: in ogni punto i `weight` fotogrammi più
/// luminosi sono quelli accesi (stesso LED, stessa luminosità), quindi niente complementari e niente soglie
/// assolute. Ogni fotogramma accende solo una piccola parte dei LED: con i comandi DOOD verificati
/// (riempi + pixel singoli) servono molti meno comandi Bluetooth per fotogramma.
/// Per 800 indirizzi: 1 + 14 fotogrammi da ~57 comandi per centralina contro 22 da ~100.
struct MappingPlan: Equatable {
    static func == (a: MappingPlan, b: MappingPlan) -> Bool { a.ledCount == b.ledCount && a.coding == b.coding }

    enum Coding: String, Codable, CaseIterable {
        case color      // colori: come la rapida, ma ogni fotogramma acceso è rosso, verde o blu
        case sparse     // rapida (predefinita per la scansione 3D)
        case binary     // robusta, quella delle versioni precedenti

        var label: String {
            switch self { case .color: return "Colori"; case .sparse: return "Rapida"; case .binary: return "Robusta" }
        }

        /// Scelta salvata per la scansione 3D.
        static var preferred: Coding {
            get { UserDefaults.standard.string(forKey: "scan3DCoding").flatMap(Coding.init(rawValue:)) ?? .sparse }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: "scan3DCoding") }
        }
    }

    enum Frame: Equatable, Hashable {
        case allOff
        case allOn
        case bit(Int, inverted: Bool)
        case word(Int)

        var label: String {
            switch self {
            case .allOff: return "Riferimento spento"
            case .allOn: return "Riferimento acceso"
            case let .bit(b, inv): return "Bit \(b + 1)\(inv ? " (complementare)" : "")"
            case let .word(j): return "Codice \(j + 1)"
            }
        }
    }

    let ledCount: Int
    let coding: Coding
    /// Binaria: bit del codice. Rapida: numero di fotogrammi-codice (`words`).
    let bits: Int
    /// Rapida: fotogrammi accesi per ogni indice (0 nella binaria).
    let weight: Int
    let frames: [Frame]
    private let codewords: [UInt64]
    private let lookup: [UInt64: Int]

    init(ledCount: Int, coding: Coding = .binary) {
        let n = max(ledCount, 1)
        self.ledCount = n
        self.coding = coding
        switch coding {
        case .binary:
            var b = 0
            while (1 << b) <= n { b += 1 }   // codici 1...n
            self.bits = max(b, 1)
            self.weight = 0
            var f: [Frame] = [.allOff, .allOn]
            for i in 0..<bits {
                f.append(.bit(i, inverted: false))
                f.append(.bit(i, inverted: true))
            }
            self.frames = f
            self.codewords = []
            self.lookup = [:]
        case .sparse, .color:
            let colors = coding == .color ? 3 : 1
            let shape = MappingPlan.sparseShape(n, colors: colors)
            self.bits = shape.words
            self.weight = shape.weight
            let all = MappingPlan.combinations(shape.words, shape.weight).flatMap { MappingPlan.colorings($0, colors: colors) }
            let picked = MappingPlan.balancedWords(all, count: n, words: shape.words, colored: coding == .color)
            self.codewords = picked
            self.lookup = Dictionary(uniqueKeysWithValues: picked.enumerated().map { ($1, $0) })
            self.frames = [.allOff] + (0..<shape.words).map { .word($0) }
        }
    }

    /// Fotogramma su cui si registra la posa della camera.
    var poseFrame: Frame { coding == .binary ? .allOn : .allOff }
    /// Fotogrammi a colori da catturare con la crominanza.
    var needsColor: Bool { coding == .color }

    /// Assegna le parole in modo che, dentro ogni blocco di `block` indirizzi (una centralina), ogni fotogramma
    /// accenda circa lo stesso numero di LED: il fotogramma più lento decide il tempo, e le centraline vanno in parallelo.
    /// Fotogrammi accesi di una parola (per la codifica a colori 2 bit per fotogramma: 0 spento, 1 R, 2 G, 3 B).
    static func litMask(_ w: UInt64, colored: Bool) -> UInt64 {
        guard colored else { return w }
        var m: UInt64 = 0
        for j in 0..<32 where (w >> UInt64(2 * j)) & 3 != 0 { m |= 1 << UInt64(j) }
        return m
    }

    /// Tutte le colorazioni (R, G, B) dei fotogrammi accesi di `mask`; con 1 colore la maschera stessa.
    static func colorings(_ mask: UInt64, colors: Int) -> [UInt64] {
        guard colors > 1 else { return [mask] }
        var out: [UInt64] = [0]
        for j in 0..<32 where (mask >> UInt64(j)) & 1 == 1 {
            out = out.flatMap { w in (1...colors).map { w | (UInt64($0) << UInt64(2 * j)) } }
        }
        return out
    }

    static func balancedWords(_ all: [UInt64], count n: Int, words m: Int, colored: Bool = false, block: Int = 200) -> [UInt64] {
        let masks = all.map { litMask($0, colored: colored) }
        var used = [Bool](repeating: false, count: all.count)
        var load = [Int](repeating: 0, count: m)
        var out: [UInt64] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            if i % block == 0 { load = [Int](repeating: 0, count: m) }
            var best = -1, bestCost = Int.max
            for (c, w0) in masks.enumerated() where !used[c] {
                let w = w0
                var cost = 0, x = w, j = 0
                while x != 0 { if x & 1 == 1 { cost += load[j] }; x >>= 1; j += 1 }
                if cost < bestCost { bestCost = cost; best = c; if cost == 0 { break } }
            }
            used[best] = true
            out.append(all[best])
            var x = masks[best], j = 0
            while x != 0 { if x & 1 == 1 { load[j] += 1 }; x >>= 1; j += 1 }
        }
        return out
    }

    /// Combinazioni di `k` fotogrammi su `m` come maschere di bit, in ordine crescente.
    static func combinations(_ m: Int, _ k: Int) -> [UInt64] {
        var out: [UInt64] = []
        func rec(_ start: Int, _ left: Int, _ acc: UInt64) {
            if left == 0 { out.append(acc); return }
            guard start <= m - left else { return }
            for i in start...(m - left) { rec(i + 1, left - 1, acc | (1 << UInt64(i))) }
        }
        rec(0, k, 0)
        return out
    }

    static func binomial(_ m: Int, _ k: Int) -> Int {
        guard k >= 0, k <= m else { return 0 }
        var r = 1.0
        for i in 0..<k { r = r * Double(m - i) / Double(i + 1) }
        return Int(r.rounded())
    }

    /// Sceglie fotogrammi e peso minimizzando il tempo stimato: attesa fissa per fotogramma più i comandi
    /// DOOD (1 riempimento + i LED accesi della centralina, ~72 comandi/s).
    static func sparseShape(_ n: Int, colors: Int = 1, perController: Int = 200, settle: Double = 0.4, commandsPerSecond: Double = 72) -> (words: Int, weight: Int) {
        var best: (words: Int, weight: Int, t: Double)?
        let leds = Double(min(n, perController))
        let pow = { (k: Int) -> Int in (0..<k).reduce(1) { a, _ in a * colors } }
        for k in (colors > 1 ? 1 : 2)...5 {
            var m = k + 1
            while binomial(m, k) * pow(k) < n && m < 32 { m += 1 }
            guard binomial(m, k) * pow(k) >= n else { continue }
            let t = Double(m + 1) * settle + (Double(m) * (1 + leds * Double(k) / Double(m)) + 1) / commandsPerSecond
            if best == nil || t < best!.t { best = (m, k, t) }
        }
        return (best!.words, best!.weight)
    }

    /// Stima dei secondi per una vista: attesa + comandi DOOD, con centraline in parallelo.
    func estimatedSeconds(perController: Int = 200, settle: Double, commandsPerSecond: Double = 72) -> Double {
        var state: [RGB]? = nil
        let leds = min(ledCount, perController)
        var commands = 0
        for f in frames {
            let target = (0..<leds).map { color(index: $0, in: f, on: RGB(r: 255, g: 255, b: 255)) }
            commands += PixelPlanner.plan(current: state, target: target).count
            state = target
        }
        return Double(frames.count) * settle + Double(commands) / commandsPerSecond
    }

    func codeword(forIndex i: Int) -> UInt64 { codewords.indices.contains(i) ? codewords[i] : 0 }
    func index(forCodeword w: UInt64) -> Int? { lookup[w] }

    static func code(forIndex i: Int) -> Int { i + 1 }

    func isOn(index: Int, in frame: Frame) -> Bool {
        switch frame {
        case .allOff: return false
        case .allOn: return true
        case let .bit(b, inv):
            let set = (MappingPlan.code(forIndex: index) >> b) & 1 == 1
            return inv ? !set : set
        case .word:
            return symbol(index: index, in: frame) != 0
        }
    }

    /// 0 spento; con la codifica a colori 1 rosso, 2 verde, 3 blu; altrimenti 1 acceso.
    func symbol(index: Int, in frame: Frame) -> Int {
        guard case let .word(j) = frame, codewords.indices.contains(index) else { return isOn(index: index, in: frame) ? 1 : 0 }
        if coding == .color { return Int((codewords[index] >> UInt64(2 * j)) & 3) }
        return Int((codewords[index] >> UInt64(j)) & 1)
    }

    static let symbolColors: [RGB] = [.black, RGB(r: 255, g: 0, b: 0), RGB(r: 0, g: 255, b: 0), RGB(r: 0, g: 0, b: 255)]

    /// Colore da mostrare: `on` per le codifiche in bianco/nero, rosso/verde/blu per quella a colori.
    func color(index: Int, in frame: Frame, on: RGB) -> RGB {
        if coding == .color, case .word = frame { return MappingPlan.symbolColors[symbol(index: index, in: frame)] }
        return isOn(index: index, in: frame) ? on : .black
    }

    func pattern(for frame: Frame, on: RGB) -> [RGB] {
        (0..<ledCount).map { isOn(index: $0, in: frame) ? on : .black }
    }

    struct Decoded: Equatable {
        /// nil se il codice non è valido o la confidenza è troppo bassa.
        let index: Int?
        let code: Int
        /// Minimo, sui bit, di |a − b| / (a + b): 0 = indeciso, 1 = nettissimo.
        let confidence: Double
    }

    /// `pairs[b] = (luminosità nel fotogramma normale, luminosità nel complementare)`.
    func decode(_ pairs: [(Float, Float)], minConfidence: Double = 0.12) -> Decoded {
        var code = 0
        var conf = 1.0
        for (b, pair) in pairs.enumerated() where b < bits {
            let (a, c) = pair
            if a > c { code |= (1 << b) }
            let sum = Double(a) + Double(c)
            let q = sum > 0 ? abs(Double(a) - Double(c)) / sum : 0
            conf = min(conf, q)
        }
        let index = code - 1
        let valid = pairs.count >= bits && index >= 0 && index < ledCount && conf >= minConfidence
        return Decoded(index: valid ? index : nil, code: code, confidence: conf)
    }
}

import Foundation

/// Operazione verificata sul dispositivo: DOOD pixel singolo o DOOD riempi-tutto.
enum PixelOp: Equatable {
    case fill(RGB)
    case pixel(Int, RGB)
}

/// Calcola il minimo di comandi DOOD per passare dallo stato noto della tela al disegno voluto.
/// Usa solo comandi verificati su ISP-B0717F: niente DOOT finché il formato con MTU 23 non è catturato.
enum PixelPlanner {
    /// - Parameters:
    ///   - current: stato noto del controller; nil se sconosciuto (allora si riempie sempre).
    ///   - target: colore per ogni indice 0..<n.
    static func plan(current: [RGB]?, target: [RGB]) -> [PixelOp] {
        guard !target.isEmpty else { return [] }
        let background = mostFrequent(target)
        let overBackground = target.indices.filter { target[$0] != background }
        let fillPlan: [PixelOp] = [.fill(background)] + overBackground.map { .pixel($0, target[$0]) }

        guard let current, current.count == target.count else { return fillPlan }
        let changed = target.indices.filter { current[$0] != target[$0] }
        if changed.isEmpty { return [] }
        let directPlan: [PixelOp] = changed.map { .pixel($0, target[$0]) }
        return directPlan.count <= fillPlan.count ? directPlan : fillPlan
    }

    /// Come `plan`, ma con al massimo `budget` comandi: se il fotogramma ne richiede di più si mandano prima
    /// i LED che sbagliano di più (eventualmente dopo un riempimento col colore di fondo); il resto arriva nei
    /// fotogrammi successivi. Così il Live resta fluido (più fotogrammi al secondo) e l'immagine converge.
    static func budgeted(current: [RGB]?, target: [RGB], budget: Int) -> [PixelOp] {
        let full = plan(current: current, target: target)
        guard budget > 0, full.count > budget, !target.isEmpty else { return full }
        func err(_ a: RGB, _ b: RGB) -> Int { abs(Int(a.r) - Int(b.r)) + abs(Int(a.g) - Int(b.g)) + abs(Int(a.b) - Int(b.b)) }
        var best: (ops: [PixelOp], residual: Int)?
        // A) Solo i pixel che sbagliano di più (tela nota).
        if let current, current.count == target.count {
            let diffs = target.indices.map { ($0, err(current[$0], target[$0])) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
            let ops = diffs.prefix(budget).map { PixelOp.pixel($0.0, target[$0.0]) }
            best = (ops, diffs.dropFirst(budget).reduce(0) { $0 + $1.1 })
        }
        // B) Riempimento col colore di fondo, poi i pixel più lontani da quel colore.
        for bg in [mostFrequent(target), medianColor(target)] {
            let diffs = target.indices.map { ($0, err(bg, target[$0])) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
            let ops = [PixelOp.fill(bg)] + diffs.prefix(max(0, budget - 1)).map { PixelOp.pixel($0.0, target[$0.0]) }
            let residual = diffs.dropFirst(max(0, budget - 1)).reduce(0) { $0 + $1.1 }
            if best == nil || residual < best!.residual { best = (ops, residual) }
        }
        return best?.ops ?? full
    }

    static func medianColor(_ colors: [RGB]) -> RGB {
        func m(_ v: [UInt8]) -> UInt8 { let s = v.sorted(); return s[s.count / 2] }
        return RGB(r: m(colors.map { $0.r }), g: m(colors.map { $0.g }), b: m(colors.map { $0.b }))
    }

    /// Applica un'operazione confermata allo stato noto.
    static func apply(_ op: PixelOp, to state: inout [RGB]) {
        switch op {
        case .fill(let c):
            for i in state.indices { state[i] = c }
        case .pixel(let i, let c):
            if state.indices.contains(i) { state[i] = c }
        }
    }

    static func mostFrequent(_ colors: [RGB]) -> RGB {
        var counts: [RGB: Int] = [:]
        var best = colors[0]
        var bestCount = 0
        for c in colors {
            let n = (counts[c] ?? 0) + 1
            counts[c] = n
            if n > bestCount { best = c; bestCount = n }
        }
        return best
    }
}

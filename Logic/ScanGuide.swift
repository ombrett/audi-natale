import Foundation
import simd

/// Dove mettersi per la prossima vista: conta, per ogni posizione attorno all'auto, quanti LED ancora
/// non visti sono rivolti verso di essa (dalla mappa di riferimento o dal progetto) e suggerisce la migliore.
enum ScanGuide {
    struct Suggestion: Equatable {
        var position: ViewPosition
        var toSee: Int      // LED ancora da vedere rivolti verso questa posizione
        var known: Int      // LED già visti che si vedranno anche da qui (servono per agganciare la vista)
    }

    /// Posizioni utilizzabili (le 8 attorno + dall'alto).
    static let candidates: [ViewPosition] = [.front, .frontRight, .right, .rearRight, .rear, .rearLeft, .left, .frontLeft, .top]

    /// Verso quale posizione "guarda" un LED: direzione orizzontale dal centro, schiacciata sulla forma dell'auto
    /// (lunga 4 m, larga 1,8 m), così un LED sulla fiancata guarda di lato e non in diagonale. Dall'alto se è sul tetto.
    static func faces(_ p: SIMD3<Double>, _ pos: ViewPosition) -> Bool {
        if pos == .top { return p.y > 1.2 }
        guard let b = pos.bearing else { return false }
        if p.y > 1.3 { return false }
        let a = atan2(p.z / 0.9, p.x / 2.0)
        var d = a - b
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        return abs(d) <= 0.95
    }

    static func suggestions(targets: [(LEDKey, SIMD3<Double>)], seen: Set<LEDKey>, done: Set<ViewPosition>) -> [Suggestion] {
        candidates.map { pos in
            var toSee = 0, known = 0
            for (k, p) in targets where faces(p, pos) {
                if seen.contains(k) { known += 1 } else { toSee += 1 }
            }
            return Suggestion(position: pos, toSee: toSee, known: known)
        }
        .sorted { a, b in
            let da = done.contains(a.position), db = done.contains(b.position)
            if da != db { return !da }
            return a.toSee != b.toSee ? a.toSee > b.toSee : a.known > b.known
        }
    }

    /// La prossima posizione consigliata: la più utile non ancora fatta. Dopo la prima vista deve anche vedere
    /// almeno 8 LED già visti, così si aggancia; se nessuna li ha, si sceglie quella accanto a una già fatta.
    static func next(targets: [(LEDKey, SIMD3<Double>)], seen: Set<LEDKey>, done: Set<ViewPosition>) -> Suggestion? {
        let all = suggestions(targets: targets, seen: seen, done: done).filter { !done.contains($0.position) && $0.toSee > 0 }
        if seen.isEmpty { return all.first }
        return all.first { $0.known >= MultiViewMapper.minShared } ?? all.first
    }

    /// Istruzioni in parole per mettersi in posizione.
    static func instructions(_ pos: ViewPosition) -> String {
        switch pos {
        case .top:
            return "Sali su uno sgabello accanto all'auto (dal lato dei LED), telefono alto e inclinato verso il tetto, a circa 1 m dal bordo."
        case .unknown:
            return ""
        default:
            let side: String
            switch pos {
            case .front: side = "davanti al muso, al centro"
            case .rear: side = "dietro, al centro del portellone"
            case .right: side = "di fronte alla fiancata destra, all'altezza della portiera"
            case .left: side = "di fronte alla fiancata sinistra, all'altezza della portiera"
            case .frontRight: side = "in diagonale davanti a destra, verso il faro destro"
            case .frontLeft: side = "in diagonale davanti a sinistra, verso il faro sinistro"
            case .rearRight: side = "in diagonale dietro a destra, verso il fanale destro"
            default: side = "in diagonale dietro a sinistra, verso il fanale sinistro"
            }
            return "Mettiti \(side), a circa 3 m dall'auto. Telefono all'altezza del petto, in verticale, che inquadri tutta quella parte dell'auto."
        }
    }
}

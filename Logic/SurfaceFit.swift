import Foundation
import simd

/// Allineamento di una scansione alla carrozzeria del modello 3D, pensato per l'auto montata solo in parte:
/// non usa il layout di progetto (il montaggio reale può essere diverso) né la forma complessiva dei punti
/// (mezza auto ha un baricentro e un asse sbagliati). Cerca rotazione attorno alla verticale e traslazione
/// che portano i LED sulla superficie dell'auto (ICP robusto da molte partenze; ARKit dà già la verticale e
/// la scala in metri). I punti che restano lontani dalla carrozzeria sono segnalati (es. striscia arrotolata).
enum SurfaceFit {
    /// Griglia uniforme per il punto più vicino.
    struct PointGrid {
        let cell: Double
        private var cells: [SIMD3<Int32>: [SIMD3<Double>]] = [:]
        let count: Int

        init(_ points: [SIMD3<Double>], cell: Double = 0.06) {
            self.cell = cell
            var c: [SIMD3<Int32>: [SIMD3<Double>]] = [:]
            for p in points { c[Self.key(p, cell), default: []].append(p) }
            cells = c
            count = points.count
        }

        static func key(_ p: SIMD3<Double>, _ cell: Double) -> SIMD3<Int32> {
            SIMD3(Int32(floor(p.x / cell)), Int32(floor(p.y / cell)), Int32(floor(p.z / cell)))
        }

        /// Punto più vicino entro una cella di distanza (nil se non c'è superficie vicina).
        func nearest(_ p: SIMD3<Double>) -> (point: SIMD3<Double>, distance: Double)? {
            let k = Self.key(p, cell)
            var best: SIMD3<Double>?
            var bd = Double.infinity
            for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                guard let list = cells[k &+ SIMD3(Int32(dx), Int32(dy), Int32(dz))] else { continue }
                for q in list { let d = simd_distance_squared(p, q); if d < bd { bd = d; best = q } }
            } } }
            return best.map { ($0, bd.squareRoot()) }
        }
    }

    /// Campiona la superficie del modello (già in coordinate auto) a voxel di `voxel` metri.
    static func sample(_ points: [SIMD3<Double>], voxel: Double = 0.015) -> [SIMD3<Double>] {
        var seen = Set<SIMD3<Int32>>()
        var out: [SIMD3<Double>] = []
        for p in points where seen.insert(PointGrid.key(p, voxel)).inserted { out.append(p) }
        return out
    }

    struct Result: Equatable {
        var alignment: CarAlignment
        var median: Double          // m, distanza mediana dalla carrozzeria
        var inlierRatio: Double     // quota di punti entro `onSurface`
        var outliers: [Int]         // indici dei punti lontani dalla carrozzeria
        var isGood: Bool { inlierRatio >= 0.6 && median <= 0.035 }

        var summary: String {
            String(format: "%.0f%% dei punti sulla carrozzeria · distanza mediana %.1f cm · %d punti lontani", inlierRatio * 100, median * 100, outliers.count)
        }
    }

    static let onSurface = 0.05

    /// car = R(phi)·p + t, solo rotazione attorno a y.
    private static func solve(_ pairs: [(SIMD3<Double>, SIMD3<Double>)]) -> (phi: Double, t: SIMD3<Double>)? {
        guard pairs.count >= 3 else { return nil }
        let n = Double(pairs.count)
        let ca = pairs.reduce(SIMD3<Double>.zero) { $0 + $1.0 } / n
        let cb = pairs.reduce(SIMD3<Double>.zero) { $0 + $1.1 } / n
        var sxx = 0.0, sxz = 0.0
        for (p, q) in pairs {
            let a = p - ca, b = q - cb
            sxx += a.x * b.x + a.z * b.z
            sxz += a.x * b.z - a.z * b.x
        }
        let phi = atan2(sxz, sxx)
        return (phi, cb - rot(phi, ca))
    }

    @inline(__always) static func rot(_ phi: Double, _ p: SIMD3<Double>) -> SIMD3<Double> {
        let c = cos(phi), s = sin(phi)
        return SIMD3(c * p.x - s * p.z, p.y, s * p.x + c * p.z)
    }

    /// ICP rifilato: a ogni passo tiene le coppie più vicine (quota `keep`) entro `maxDist`.
    private static func icp(_ pts: [SIMD3<Double>], grid: PointGrid, phi: Double, t: SIMD3<Double>, iterations: Int,
                            keep: Double = 0.8) -> (phi: Double, t: SIMD3<Double>, cost: Double) {
        var phi = phi, t = t, cost = Double.infinity
        for it in 0..<iterations {
            var pairs: [(SIMD3<Double>, SIMD3<Double>, Double)] = []
            pairs.reserveCapacity(pts.count)
            for p in pts {
                if let q = grid.nearest(rot(phi, p) + t) { pairs.append((p, q.point, q.distance)) }
            }
            // Penalità per i punti senza superficie vicina: conta come distanza massima della griglia.
            let missing = pts.count - pairs.count
            pairs.sort { $0.2 < $1.2 }
            let k = max(3, Int(Double(pairs.count) * keep))
            let kept = Array(pairs.prefix(k))
            cost = (kept.map { $0.2 }.reduce(0, +) + Double(missing) * grid.cell * 1.5) / Double(max(1, kept.count + missing))
            guard let s = solve(kept.map { ($0.0, $0.1) }) else { break }
            let moved = abs(s.phi - phi) + simd_length(s.t - t)
            phi = s.phi; t = s.t
            if moved < 1e-4 && it > 2 { break }
        }
        // Costo per confrontare le partenze: media non rifilata delle distanze (limitate a 15 cm), così
        // una parte (es. il cofano) non può "appoggiarsi" sul tetto lasciando fuori il resto.
        var total = 0.0
        for p in pts { total += min(grid.nearest(rot(phi, p) + t)?.distance ?? 0.15, 0.15) }
        cost = total / Double(max(pts.count, 1))
        return (phi, t, cost)
    }

    /// Allinea i punti della scansione (mondo AR) alla superficie dell'auto.
    static func fit(scan: [SIMD3<Double>], surface: PointGrid, carCenters: [SIMD3<Double>] = [SIMD3(-1.2, 0.8, 0), SIMD3(0, 0.8, 0), SIMD3(1.2, 0.8, 0), SIMD3(0, 1.25, 0)]) -> Result? {
        guard scan.count >= 8, surface.count > 0 else { return nil }
        // Partenze grossolane su un sottoinsieme, poi rifinitura su tutti i punti.
        let stride = max(1, scan.count / 250)
        let coarse = Swift.stride(from: 0, to: scan.count, by: stride).map { scan[$0] }
        let centroid = coarse.reduce(SIMD3<Double>.zero, +) / Double(coarse.count)
        var best: (phi: Double, t: SIMD3<Double>, cost: Double)?
        for deg in Swift.stride(from: 0.0, to: 360.0, by: 30.0) {
            let phi = deg * .pi / 180
            for c in carCenters {
                let t = c - rot(phi, centroid)
                let r = icp(coarse, grid: surface, phi: phi, t: t, iterations: 12)
                if best == nil || r.cost < best!.cost { best = r }
            }
        }
        guard let b = best else { return nil }
        let fine = icp(scan, grid: surface, phi: b.phi, t: b.t, iterations: 25)
        var dists: [Double] = []
        var outliers: [Int] = []
        for (i, p) in scan.enumerated() {
            let d = surface.nearest(rot(fine.phi, p) + fine.t)?.distance ?? .infinity
            dists.append(d)
            if d > onSurface { outliers.append(i) }
        }
        let sorted = dists.sorted()
        let median = sorted[sorted.count / 2].isFinite ? sorted[sorted.count / 2] : 1
        // CarAlignment: car = scale·R(−yaw)·(p − offset) ⇒ yaw = −phi, offset = −R(−phi)·t.
        let offset = -rot(-fine.phi, fine.t)
        return Result(alignment: CarAlignment(yaw: -fine.phi, offset: offset, scale: 1), median: median,
                      inlierRatio: Double(scan.count - outliers.count) / Double(scan.count), outliers: outliers)
    }
}

/// Copertura di una mappa (anche parziale) rispetto alle centraline e al layout di progetto.
struct MapCoverage: Equatable {
    struct Row: Equatable { var letter: String; var name: String; var mapped: Int; var total: Int }
    var controllers: [Row] = []
    var zones: [AdaptiveEffects.Zone: (mapped: Int, expected: Int)] = [:]
    var mappedAddresses = 0
    var totalAddresses = 0
    var fraction: Double { totalAddresses > 0 ? Double(mappedAddresses) / Double(totalAddresses) : 0 }

    static func == (a: MapCoverage, b: MapCoverage) -> Bool {
        a.controllers == b.controllers && a.mappedAddresses == b.mappedAddresses && a.totalAddresses == b.totalAddresses
            && a.zones.keys.sorted { $0.order < $1.order } == b.zones.keys.sorted { $0.order < $1.order }
            && a.zones.allSatisfy { k, v in b.zones[k]?.mapped == v.mapped && b.zones[k]?.expected == v.expected }
    }

    /// Indirizzi trovati per centralina e, se c'è il progetto, quanti indirizzi di ogni zona prevista sono mappati.
    static func compute(_ map: CarMap, controllers: [ControllerConfig], design: [LEDLayoutImport.Point]?) -> MapCoverage {
        let list = ControllerResolver.effective(controllers, map: map)
        let found = Set(map.leds.map { $0.key })
        var c = MapCoverage()
        for (i, ctrl) in list.enumerated() {
            let total = min(ctrl.ledCount, IdealProtocol.maxSafeLEDs)
            let mapped = found.filter { $0.controller == ctrl.id && $0.pixel < total }.count
            c.controllers.append(Row(letter: controllerLetter(i), name: ctrl.name, mapped: mapped, total: total))
            c.mappedAddresses += mapped
            c.totalAddresses += total
        }
        if let design {
            var expected: [AdaptiveEffects.Zone: Set<Int>] = [:]
            var mapped: [AdaptiveEffects.Zone: Set<Int>] = [:]
            for p in design {
                guard let zn = p.zone, let z = AdaptiveEffects.Zone(rawValue: zn), list.indices.contains(p.controller) else { continue }
                let g = p.controller * 1000 + p.pixel
                expected[z, default: []].insert(g)
                if found.contains(LEDKey(controller: list[p.controller].id, pixel: p.pixel)) { mapped[z, default: []].insert(g) }
            }
            for (z, e) in expected { c.zones[z] = (mapped[z]?.count ?? 0, e.count) }
        }
        return c
    }

    /// Posizioni di progetto degli indirizzi non ancora mappati (per mostrarli in trasparenza).
    static func missingDesignPoints(_ map: CarMap, controllers: [ControllerConfig], design: [LEDLayoutImport.Point]) -> [SIMD3<Double>] {
        let list = ControllerResolver.effective(controllers, map: map)
        let found = Set(map.leds.map { $0.key })
        return design.compactMap { p in
            guard list.indices.contains(p.controller) else { return nil }
            return found.contains(LEDKey(controller: list[p.controller].id, pixel: p.pixel)) ? nil : p.position
        }
    }
}

extension Codebook {
    /// Codebook limitato alle centraline indicate (es. solo quelle collegate durante la scansione).
    init(controllers: [ControllerConfig], only: Set<UUID>) {
        self.init(controllers: controllers.filter { only.contains($0.id) })
    }
}

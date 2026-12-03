import Foundation
import simd

/// Allineamento di una scansione alla carrozzeria del modello 3D, pensato per l'auto montata solo in parte:
/// non usa il layout di progetto (il montaggio reale può essere diverso) né la forma complessiva dei punti
/// (mezza auto ha un baricentro e un asse sbagliati). Cerca rotazione attorno alla verticale e traslazione
/// che portano i LED sulla superficie dell'auto (ICP robusto da molte partenze; ARKit dà già la verticale e
/// la scala in metri). I punti che restano lontani dalla carrozzeria sono segnalati (es. striscia arrotolata).
enum SurfaceFit {
    /// Griglia uniforme per il punto più vicino entro una distanza massima.
    struct PointGrid {
        let cell: Double
        private var cells: [SIMD3<Int32>: [SIMD3<Double>]] = [:]
        let count: Int

        init(_ points: [SIMD3<Double>], cell: Double) {
            self.cell = cell
            var c: [SIMD3<Int32>: [SIMD3<Double>]] = [:]
            for p in points { c[Self.key(p, cell), default: []].append(p) }
            cells = c
            count = points.count
        }

        static func key(_ p: SIMD3<Double>, _ cell: Double) -> SIMD3<Int32> {
            SIMD3(Int32(floor(p.x / cell)), Int32(floor(p.y / cell)), Int32(floor(p.z / cell)))
        }

        /// Punto più vicino entro `maxDistance` (nil se la superficie è più lontana).
        func nearest(_ p: SIMD3<Double>, maxDistance: Double) -> (point: SIMD3<Double>, distance: Double)? {
            let k = Self.key(p, cell)
            let r = Int32(max(1, Int(ceil(maxDistance / cell))))
            var best: SIMD3<Double>?
            var bd = maxDistance * maxDistance
            for dx in -r...r { for dy in -r...r { for dz in -r...r {
                guard let list = cells[k &+ SIMD3(dx, dy, dz)] else { continue }
                for q in list { let d = simd_distance_squared(p, q); if d < bd { bd = d; best = q } }
            } } }
            return best.map { ($0, bd.squareRoot()) }
        }
    }

    /// Superficie dell'auto a due risoluzioni: grossolana per agganciare da lontano, fine per la precisione.
    struct Surface {
        let fine: PointGrid
        let coarse: PointGrid
        var count: Int { fine.count }

        init(_ points: [SIMD3<Double>]) {
            fine = PointGrid(points, cell: 0.09)
            coarse = PointGrid(SurfaceFit.voxel(points, 0.05), cell: 0.25)
        }
    }

    /// Allineamento da una posa "car = R(phi)·p + t".
    static func alignment(phi: Double, t: SIMD3<Double>) -> CarAlignment {
        CarAlignment(yaw: -phi, offset: -rot(-phi, t), scale: 1)
    }

    /// Valuta una posa sulla carrozzeria (distanze, punti lontani).
    static func evaluate(scan: [SIMD3<Double>], surface: Surface, phi: Double, t: SIMD3<Double>) -> Result {
        var dists: [Double] = []
        var outliers: [Int] = []
        for (i, p) in scan.enumerated() {
            let d = surface.fine.nearest(rot(phi, p) + t, maxDistance: 0.5)?.distance ?? .infinity
            dists.append(d)
            if d > onSurface { outliers.append(i) }
        }
        let sorted = dists.sorted()
        let m = sorted.isEmpty ? 1 : (sorted[sorted.count / 2].isFinite ? sorted[sorted.count / 2] : 1)
        return Result(alignment: alignment(phi: phi, t: t), median: m,
                      inlierRatio: scan.isEmpty ? 0 : Double(scan.count - outliers.count) / Double(scan.count), outliers: outliers)
    }

    /// Piccola rifinitura vicino alla posa identità (punti già in coordinate auto): accettata solo se migliora
    /// e resta entro `maxShift` metri e `maxTurn` radianti.
    static func refineNear(scan: [SIMD3<Double>], surface: Surface, maxShift: Double, maxTurn: Double) -> Result {
        let all = Array(scan.indices)
        let base = cost(all, scan, surface, 0, .zero, prior: nil)
        let r = icp(all, scan, surface, phi: 0, t: .zero, iterations: 15, scheduled: false, keep: 0.8, prior: nil)
        let c = median3(scan)
        let shift = simd_distance(rot(r.phi, c) + r.t, c)
        if r.cost < base - 1e-4, abs(r.phi) <= maxTurn, shift <= maxShift {
            return evaluate(scan: scan, surface: surface, phi: r.phi, t: r.t)
        }
        return evaluate(scan: scan, surface: surface, phi: 0, t: .zero)
    }

    /// Mediana per asse (robusta ai punti lontani).
    static func median3(_ pts: [SIMD3<Double>]) -> SIMD3<Double> {
        guard !pts.isEmpty else { return .zero }
        func m(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        return SIMD3(m(pts.map { $0.x }), m(pts.map { $0.y }), m(pts.map { $0.z }))
    }

    /// Quanto una mappa già allineata sta sulla carrozzeria: media delle distanze limitate a 15 cm (più basso = meglio).
    static func surfaceCost(_ carPoints: [SIMD3<Double>], _ s: Surface) -> Double {
        guard !carPoints.isEmpty else { return 0.15 }
        return carPoints.reduce(0) { $0 + (s.fine.nearest($1, maxDistance: 0.15)?.distance ?? 0.15) } / Double(carPoints.count)
    }

    static func voxel(_ points: [SIMD3<Double>], _ size: Double) -> [SIMD3<Double>] {
        var seen = Set<SIMD3<Int32>>()
        var out: [SIMD3<Double>] = []
        for p in points where seen.insert(PointGrid.key(p, size)).inserted { out.append(p) }
        return out
    }

    /// Campiona la superficie dei triangoli (non solo i vertici: i pannelli grandi hanno pochi vertici)
    /// ogni `spacing` metri, poi tiene un punto per voxel.
    static func sample(triangles parts: [(positions: [SIMD3<Float>], indices: [UInt32])], spacing: Double = 0.015) -> [SIMD3<Double>] {
        var pts: [SIMD3<Double>] = []
        for part in parts {
            let P = part.positions, I = part.indices
            var k = 0
            while k + 2 < I.count {
                let a = SIMD3<Double>(P[Int(I[k])]), b = SIMD3<Double>(P[Int(I[k + 1])]), c = SIMD3<Double>(P[Int(I[k + 2])])
                k += 3
                let e = max(simd_distance(a, b), simd_distance(b, c), simd_distance(c, a))
                let n = max(1, Int(ceil(e / spacing)))
                if n == 1 { pts.append(a); pts.append(b); pts.append(c); continue }
                for i in 0...n {
                    for j in 0...(n - i) {
                        let u = Double(i) / Double(n), v = Double(j) / Double(n)
                        pts.append(a * (1 - u - v) + b * u + c * v)
                    }
                }
            }
        }
        return voxel(pts, spacing)
    }

    struct Result: Equatable {
        var alignment: CarAlignment
        var median: Double          // m, distanza mediana dalla carrozzeria
        var inlierRatio: Double     // quota di punti entro `onSurface`
        var outliers: [Int]         // indici dei punti lontani dalla carrozzeria
        var isGood: Bool { inlierRatio >= 0.5 && median <= 0.04 }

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

    /// Materiali su cui un LED può stare (niente vetri, fari, ruote, interni).
    static func isLEDSurface(material name: String?) -> Bool {
        guard let n = name?.lowercased() else { return true }
        let no = ["interior", "undercarrier", "rotor", "caliper", "brake", "window", "glass", "light", "drl",
                  "reflector", "rim", "tire", "tyre", "mirror", "plate", "red"]
        return !no.contains { n.contains($0) }
    }

    /// Insieme di voxel occupati dalla superficie, per tracciare raggi velocemente.
    struct Occupancy {
        let voxel: Double
        private let cells: Set<SIMD3<Int32>>
        init(_ points: [SIMD3<Double>], voxel: Double = 0.015) {
            self.voxel = voxel
            cells = Set(points.map { PointGrid.key($0, voxel) })
        }
        func contains(_ p: SIMD3<Double>) -> Bool { cells.contains(PointGrid.key(p, voxel)) }
    }

    /// Primo punto della superficie colpito dal raggio (entro `maxDistance` m), affinato sul punto più vicino.
    static func cast(origin: SIMD3<Double>, direction: SIMD3<Double>, occupancy: Occupancy, surface: Surface,
                     minDistance: Double = 0.15, maxDistance: Double = 9) -> SIMD3<Double>? {
        let d = simd_normalize(direction)
        let step = occupancy.voxel * 0.5
        var s = minDistance
        while s < maxDistance {
            let p = origin + d * s
            if occupancy.contains(p) {
                return surface.fine.nearest(p, maxDistance: 0.04)?.point ?? p
            }
            s += step
        }
        return nil
    }

    @inline(__always) static func rot(_ phi: Double, _ p: SIMD3<Double>) -> SIMD3<Double> {
        let c = cos(phi), s = sin(phi)
        return SIMD3(c * p.x - s * p.z, p.y, s * p.x + c * p.z)
    }

    /// Costo per confrontare le soluzioni: media delle distanze limitate a 15 cm (non rifilata, così una parte
    /// non può "appoggiarsi" altrove lasciando fuori il resto). Con il progetto come riferimento si aggiunge
    /// un termine debole (×0.1, limitato a 50 cm) che distingue pose ugualmente "sulla carrozzeria"
    /// (es. una fiancata scivolata lungo l'auto o ruotata di 180°): non sposta i punti, sceglie solo tra le pose.
    typealias Penalty = (Double, SIMD3<Double>) -> Double

    static func cost(_ idx: [Int], _ scan: [SIMD3<Double>], _ s: Surface, _ phi: Double, _ t: SIMD3<Double>,
                     prior: [[SIMD3<Double>]]?, weight: Double = 0.1, penalty: Penalty? = nil) -> Double {
        var total = 0.0, pr = 0.0
        for i in idx {
            let q = rot(phi, scan[i]) + t
            total += s.fine.nearest(q, maxDistance: 0.15)?.distance ?? 0.15
            if let prior { pr += prior[i].map { simd_distance($0, q) }.min().map { min($0, 0.5) } ?? 0.5 }
        }
        let n = Double(max(idx.count, 1))
        return total / n + weight * pr / n + (penalty?(phi, t) ?? 0)
    }

    /// Posizioni di progetto (le due copie della Y) per ogni punto scansionato, per `fit(prior:)`.
    static func designPrior(keys: [LEDKey], design: [EffectPoint]) -> [[SIMD3<Double>]]? {
        var byKey: [LEDKey: [SIMD3<Double>]] = [:]
        for p in design { byKey[p.key, default: []].append(p.position) }
        let out = keys.map { byKey[$0] ?? [] }
        return out.contains { !$0.isEmpty } ? out : nil
    }

    /// ICP rifilato con raggio di ricerca decrescente (50 cm → 20 cm → 9 cm).
    private static func icp(_ idx: [Int], _ scan: [SIMD3<Double>], _ s: Surface, phi: Double, t: SIMD3<Double>, iterations: Int,
                            scheduled: Bool, keep: Double, prior: [[SIMD3<Double>]]?, weight: Double = 0.1,
                            penalty: Penalty? = nil) -> (phi: Double, t: SIMD3<Double>, cost: Double) {
        var phi = phi, t = t
        let pts = idx.map { scan[$0] }
        for it in 0..<iterations {
            let (grid, radius): (PointGrid, Double) = !scheduled ? (s.fine, 0.09) : (it < 4 ? (s.coarse, 0.5) : (it < 8 ? (s.coarse, 0.2) : (s.fine, 0.09)))
            var pairs: [(SIMD3<Double>, SIMD3<Double>, Double)] = []
            pairs.reserveCapacity(pts.count)
            for p in pts { if let q = grid.nearest(rot(phi, p) + t, maxDistance: radius) { pairs.append((p, q.point, q.distance)) } }
            guard pairs.count >= 3 else { break }
            pairs.sort { $0.2 < $1.2 }
            let kept = pairs.prefix(max(3, Int(Double(pairs.count) * keep)))
            guard let sol = solve(kept.map { ($0.0, $0.1) }) else { break }
            let moved = abs(sol.phi - phi) + simd_length(sol.t - t)
            phi = sol.phi; t = sol.t
            if moved < 1e-5 && it > 9 { break }
        }
        return (phi, t, cost(idx, scan, s, phi, t, prior: prior, weight: weight, penalty: penalty))
    }

    /// Allinea i punti della scansione (mondo AR) alla superficie dell'auto.
    /// `penalty`: costo aggiuntivo per posa (es. le posizioni della fotocamera indicate per ogni vista).
    static func fit(scan: [SIMD3<Double>], surface: Surface, prior: [[SIMD3<Double>]]? = nil, penalty: Penalty? = nil,
                    carCenters: [SIMD3<Double>] = [-1.5, -0.75, 0, 0.75, 1.5].flatMap { x in [0.6, 1.1].map { SIMD3(x, $0, 0) } }) -> Result? {
        guard scan.count >= 8, surface.count > 0 else { return nil }
        // 0) Punti lontani (riflessi sul pavimento, codici sbagliati a metri di distanza) fuori dalle partenze:
        //    mediana invece della media e solo i punti entro 3 m da essa.
        let med = median3(scan)
        var near = scan.indices.filter { simd_distance(scan[$0], med) < 3.0 }
        if near.count < 8 { near = Array(scan.indices) }
        // 1) Molte partenze (rotazione ogni 20°, dieci posizioni) su un sottoinsieme.
        let stride = max(1, near.count / 250)
        let coarse = Swift.stride(from: 0, to: near.count, by: stride).map { near[$0] }
        let all = Array(scan.indices)
        let prior = prior.flatMap { $0.count == scan.count ? $0 : nil }
        let centroid = median3(coarse.map { scan[$0] })
        var best: (phi: Double, t: SIMD3<Double>, cost: Double)?
        for deg in Swift.stride(from: 0.0, to: 360.0, by: 20.0) {
            let phi = deg * .pi / 180
            for c in carCenters {
                let r = icp(coarse, scan, surface, phi: phi, t: c - rot(phi, centroid), iterations: 14, scheduled: true, keep: 0.8, prior: prior, penalty: penalty)
                if best == nil || r.cost < best!.cost { best = r }
            }
        }
        guard let b = best else { return nil }
        return refine(scan: scan, surface: surface, phi: b.phi, t: b.t, prior: prior, penalty: penalty)
    }

    /// Rifinitura locale da una posa iniziale (ICP su tutti i punti + piccoli spostamenti che abbassano il costo).
    static func refine(scan: [SIMD3<Double>], surface: Surface, phi: Double, t: SIMD3<Double>,
                       prior: [[SIMD3<Double>]]? = nil, penalty: Penalty? = nil) -> Result? {
        guard !scan.isEmpty, surface.count > 0 else { return nil }
        let all = Array(scan.indices)
        let prior = prior.flatMap { $0.count == scan.count ? $0 : nil }
        var b = (phi: phi, t: t, cost: 0.0)
        // 2) Rifinitura su tutti i punti.
        b = icp(all, scan, surface, phi: b.phi, t: b.t, iterations: 25, scheduled: false, keep: 0.8, prior: prior, penalty: penalty)
        // 3) Il progetto ha scelto la zona giusta; da qui decide la carrozzeria (riferimento molto più debole,
        //    così un montaggio spostato di qualche cm rispetto al progetto non tira fuori i punti).
        let w3 = 0.02
        b.cost = cost(all, scan, surface, b.phi, b.t, prior: prior, weight: w3, penalty: penalty)
        // Uscita dai minimi locali (scivolamenti lungo superfici lisce come il cofano): piccoli spostamenti
        //    e rotazioni, si tiene solo ciò che abbassa il costo.
        var improved = true, rounds = 0
        while improved && rounds < 6 {
            improved = false
            rounds += 1
            for axis in 0..<3 {
                for d in [-0.2, -0.1, -0.05, 0.05, 0.1, 0.2] {
                    var t2 = b.t; t2[axis] += d
                    let r = icp(all, scan, surface, phi: b.phi, t: t2, iterations: 10, scheduled: false, keep: 0.9, prior: prior, weight: w3, penalty: penalty)
                    if r.cost < b.cost - 1e-4 { b = r; improved = true }
                }
            }
            for dp in [-0.1, -0.05, 0.05, 0.1] {
                let r = icp(all, scan, surface, phi: b.phi + dp, t: b.t, iterations: 10, scheduled: false, keep: 0.9, prior: prior, weight: w3, penalty: penalty)
                if r.cost < b.cost - 1e-4 { b = r; improved = true }
            }
        }
        var dists: [Double] = []
        var outliers: [Int] = []
        for (i, p) in scan.enumerated() {
            let d = surface.fine.nearest(rot(b.phi, p) + b.t, maxDistance: 0.5)?.distance ?? .infinity
            dists.append(d)
            if d > onSurface { outliers.append(i) }
        }
        let sorted = dists.sorted()
        let median = sorted[sorted.count / 2].isFinite ? sorted[sorted.count / 2] : 1
        // CarAlignment: car = scale·R(−yaw)·(p − offset) ⇒ yaw = −phi, offset = −R(−phi)·t.
        return Result(alignment: CarAlignment(yaw: -b.phi, offset: -rot(-b.phi, b.t), scale: 1), median: median,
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
    init(controllers: [ControllerConfig], only: Set<UUID>, coding: MappingPlan.Coding = .binary) {
        self.init(controllers: controllers.filter { only.contains($0.id) }, coding: coding)
    }
}

import Foundation
import simd

/// Da dove è stata fatta una vista, rispetto all'auto (lo sceglie l'utente prima di scansionare).
enum ViewPosition: String, Codable, CaseIterable, Identifiable {
    case front, frontRight, right, rearRight, rear, rearLeft, left, frontLeft, top, unknown
    var id: String { rawValue }

    var label: String {
        switch self {
        case .front: return "Davanti"
        case .frontRight: return "Anteriore destro"
        case .right: return "Lato destro"
        case .rearRight: return "Posteriore destro"
        case .rear: return "Dietro"
        case .rearLeft: return "Posteriore sinistro"
        case .left: return "Lato sinistro"
        case .frontLeft: return "Anteriore sinistro"
        case .top: return "Dall'alto"
        case .unknown: return "Non indicata"
        }
    }

    /// Direzione dal centro dell'auto alla fotocamera in coordinate auto (x avanti, z destra): angolo in radianti.
    var bearing: Double? {
        switch self {
        case .front: return 0
        case .frontRight: return .pi / 4
        case .right: return .pi / 2
        case .rearRight: return 3 * .pi / 4
        case .rear: return .pi
        case .rearLeft: return -3 * .pi / 4
        case .left: return -.pi / 2
        case .frontLeft: return -.pi / 4
        case .top, .unknown: return nil
        }
    }

    /// Riconosce i nomi delle viste salvate con le versioni precedenti.
    init(name: String) {
        self = ViewPosition.allCases.first { $0.label.lowercased() == name.lowercased() } ?? .unknown
    }
}

/// Mappatura multi-vista come nelle Twinkly: i LED stessi (che hanno un codice unico) collegano le viste.
/// 1) Ogni vista si aggancia alle precedenti con i LED in comune (non si fida del tracciamento AR, che può saltare).
/// 2) La nuvola unica si appoggia sul modello, usando anche da dove è stata fatta ogni vista (niente lati scambiati).
/// 3) Ogni LED va dove il raggio della fotocamera tocca la carrozzeria (niente errori di profondità sui vetri).
enum MultiViewMapper {
    struct ViewLink: Equatable {
        var view: Int
        var shared: Int          // LED in comune con le viste già agganciate
        var inliers: Int         // quanti combaciano dopo l'aggancio
        var linked: Bool         // agganciata con i LED (altrimenti resta la posa AR)
        var isAnchor: Bool
        var correctionCm: Double // di quanto è stata spostata rispetto alla posa AR
        var toReference = false  // agganciata a una mappa di riferimento
        var byTracking = false   // pochi LED in comune: messa con il tracciamento AR delle altre viste e verificata sulla carrozzeria

        var note: String {
            if isAnchor { return "Vista di riferimento" }
            if byTracking { return "Agganciata con il tracciamento delle altre viste: \(inliers) LED sulla carrozzeria" }
            if toReference {
                return linked ? "Agganciata alla mappa di riferimento: \(inliers) LED in comune"
                              : "Non agganciata: solo \(shared) LED in comune con la mappa di riferimento e le altre viste. Rifai la vista inquadrando LED già mappati."
            }
            if linked { return String(format: "Agganciata: %d LED in comune (corretta di %.0f cm)", inliers, correctionCm) }
            return shared < MultiViewMapper.minShared
                ? "Non agganciata: solo \(shared) LED in comune. Rifai la vista includendo anche una parte già scansionata."
                : "Non agganciata: i LED in comune non combaciano. Rifai la vista tenendo fermo il telefono."
        }
    }

    static let minShared = 8

    /// Trasformazione di una vista: p' = R(phi)·p + t (rotazione solo attorno alla verticale: la gravità di ARKit è affidabile).
    struct Pose { var phi: Double; var t: SIMD3<Double> }

    // MARK: 1) Aggancio delle viste

    /// `seed`: posizioni note (coordinate auto) di una mappa di riferimento. Con il seme ogni vista si aggancia
    /// direttamente a quella mappa (o alle viste già agganciate) e tutto finisce in coordinate auto.
    static func register(_ obs: [LEDObservation], seed: [LEDKey: [SIMD3<Double>]]? = nil) -> (poses: [Int: Pose], links: [ViewLink]) {
        var byView: [Int: [(LEDKey, SIMD3<Double>)]] = [:]
        for o in obs { if let p = o.point { byView[o.view, default: []].append((o.key, p)) } }
        let allViews = Set(obs.map { $0.view })
        var poses: [Int: Pose] = [:]
        var links: [ViewLink] = []
        if let seed, !seed.isEmpty {
            var registered = seed
            var pending = Set(byView.keys)
            while !pending.isEmpty {
                let v = pending.max { a, b in
                    let sa = (byView[a] ?? []).filter { registered[$0.0] != nil }.count
                    let sb = (byView[b] ?? []).filter { registered[$0.0] != nil }.count
                    return sa < sb || (sa == sb && a > b)
                }!
                pending.remove(v)
                let pts = byView[v] ?? []
                let shared = pts.filter { registered[$0.0] != nil }
                var link = ViewLink(view: v, shared: shared.count, inliers: 0, linked: false, isAnchor: false, correctionCm: 0, toReference: true)
                if shared.count >= minShared, let r = solveView(shared, registered, tolerance: 0.12, identityFirst: false) {
                    link.inliers = r.inliers
                    if r.inliers >= max(minShared, Int(Double(shared.count) * 0.3)) {
                        link.linked = true
                        poses[v] = r.pose
                        for (k, p) in pts { registered[k, default: []].append(SurfaceFit.rot(r.pose.phi, p) + r.pose.t) }
                    }
                }
                links.append(link)
            }
            for v in allViews where !links.contains(where: { $0.view == v }) {
                links.append(ViewLink(view: v, shared: 0, inliers: 0, linked: false, isAnchor: false, correctionCm: 0, toReference: true))
            }
            return (poses, links.sorted { $0.view < $1.view })
        }
        guard let anchor = byView.max(by: { $0.value.count < $1.value.count || ($0.value.count == $1.value.count && $0.key > $1.key) })?.key else {
            for v in allViews.sorted() { poses[v] = Pose(phi: 0, t: .zero); links.append(ViewLink(view: v, shared: 0, inliers: 0, linked: false, isAnchor: false, correctionCm: 0)) }
            return (poses, links)
        }
        var registered: [LEDKey: [SIMD3<Double>]] = [:]
        func add(_ v: Int, _ pose: Pose) {
            for (k, p) in byView[v] ?? [] { registered[k, default: []].append(SurfaceFit.rot(pose.phi, p) + pose.t) }
        }
        poses[anchor] = Pose(phi: 0, t: .zero)
        links.append(ViewLink(view: anchor, shared: 0, inliers: byView[anchor]?.count ?? 0, linked: true, isAnchor: true, correctionCm: 0))
        add(anchor, poses[anchor]!)
        var pending = Set(byView.keys).subtracting([anchor])
        while !pending.isEmpty {
            // La vista con più LED in comune con quelle già agganciate.
            let v = pending.max { a, b in
                let sa = (byView[a] ?? []).filter { registered[$0.0] != nil }.count
                let sb = (byView[b] ?? []).filter { registered[$0.0] != nil }.count
                return sa < sb || (sa == sb && a > b)
            }!
            pending.remove(v)
            let pts = byView[v] ?? []
            let shared = pts.filter { registered[$0.0] != nil }
            var pose = Pose(phi: 0, t: .zero)
            var link = ViewLink(view: v, shared: shared.count, inliers: 0, linked: false, isAnchor: false, correctionCm: 0)
            if shared.count >= minShared, let r = solveView(shared, registered) {
                link.inliers = r.inliers
                if r.inliers >= max(minShared, Int(Double(shared.count) * 0.3)) {
                    pose = r.pose
                    link.linked = true
                    let c = pts.map { $0.1 }.reduce(SIMD3<Double>.zero, +) / Double(max(pts.count, 1))
                    link.correctionCm = simd_distance(SurfaceFit.rot(pose.phi, c) + pose.t, c) * 100
                }
            }
            poses[v] = pose
            links.append(link)
            add(v, pose)
        }
        for v in allViews where poses[v] == nil {
            poses[v] = Pose(phi: 0, t: .zero)
            links.append(ViewLink(view: v, shared: 0, inliers: 0, linked: false, isAnchor: false, correctionCm: 0))
        }
        return (poses, links.sorted { $0.view < $1.view })
    }

    /// RANSAC su coppie di LED in comune (ogni indirizzo può avere due copie a Y), poi minimi quadrati.
    static func solveView(_ shared: [(LEDKey, SIMD3<Double>)], _ reg: [LEDKey: [SIMD3<Double>]], tolerance tol: Double = 0.08, identityFirst: Bool = true) -> (pose: Pose, inliers: Int)? {
        func inliers(_ pose: Pose) -> [(SIMD3<Double>, SIMD3<Double>)] {
            var out: [(SIMD3<Double>, SIMD3<Double>)] = []
            for (k, p) in shared {
                let q = SurfaceFit.rot(pose.phi, p) + pose.t
                if let best = reg[k]?.min(by: { simd_distance($0, q) < simd_distance($1, q) }), simd_distance(best, q) < tol { out.append((p, best)) }
            }
            return out
        }
        var best = Pose(phi: 0, t: .zero)
        var bestIn = identityFirst ? inliers(best) : []
        var rng = SplitMix(seed: UInt64(shared.count) &* 2654435761)
        let n = shared.count
        for _ in 0..<(identityFirst ? 600 : 1500) {
            let i = Int(rng.next() % UInt64(n)), j = Int(rng.next() % UInt64(n))
            guard i != j else { continue }
            let (ki, pi) = shared[i], (kj, pj) = shared[j]
            guard let qis = reg[ki], let qjs = reg[kj] else { continue }
            let qi = qis[Int(rng.next() % UInt64(qis.count))], qj = qjs[Int(rng.next() % UInt64(qjs.count))]
            let dp = pj - pi, dq = qj - qi
            let lp = simd_length(SIMD2(dp.x, dp.z)), lq = simd_length(SIMD2(dq.x, dq.z))
            guard lp > 0.25, abs(lp - lq) < max(0.1, tol), abs(dp.y - dq.y) < max(0.1, tol) else { continue }
            let phi = atan2(dq.z, dq.x) - atan2(dp.z, dp.x)
            let t = qi - SurfaceFit.rot(phi, pi)
            let cand = Pose(phi: phi, t: t)
            let inl = inliers(cand)
            if inl.count > bestIn.count { best = cand; bestIn = inl }
        }
        guard bestIn.count >= 3 else { return nil }
        for _ in 0..<3 {
            guard let s = solve4(bestIn) else { break }
            let p = Pose(phi: s.phi, t: s.t)
            let inl = inliers(p)
            if inl.count >= bestIn.count { best = p; bestIn = inl } else { break }
        }
        return (best, bestIn.count)
    }

    /// q = R(phi)·p + t ai minimi quadrati (rotazione attorno a y).
    static func solve4(_ pairs: [(SIMD3<Double>, SIMD3<Double>)]) -> (phi: Double, t: SIMD3<Double>)? {
        guard pairs.count >= 2 else { return nil }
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
        return (phi, cb - SurfaceFit.rot(phi, ca))
    }

    // MARK: 2) + 3) Mappa completa

    struct Result {
        var leds: [PhysicalLED]          // in coordinate auto (allineamento identità)
        var observations: [LEDObservation] // in coordinate auto
        var links: [ViewLink]
        var onSurface: Int               // LED messi con il raggio sulla carrozzeria
        var fromDepth: Int               // LED messi con la profondità (raggio senza superficie)
        var fit: SurfaceFit.Result
        /// LED in comune con la mappa di riferimento usati per l'appoggio (0 = appoggio per forma).
        var referenceMatches = 0
        var summary: String {
            let linked = links.filter { $0.linked }.count
            let ref = referenceMatches > 0 ? String(format: " · appoggiata sulla mappa di riferimento (%d LED)", referenceMatches) : ""
            return String(format: "%d/%d viste agganciate · %d LED sulla carrozzeria · %d dalla profondità · %@",
                          linked, links.count, onSurface, fromDepth, fit.summary) + ref
        }
    }

    /// `positions`: da dove è stata fatta ogni vista; `copies`: LED fisici per indirizzo per centralina.
    /// `reference`: posizioni già note (coordinate auto) per indirizzo, es. una mappa sistemata. Se la scansione
    /// ne contiene abbastanza, si appoggia su quelle confrontando i numeri dei LED (nessuna ambiguità di forma),
    /// poi una piccola rifinitura sulla carrozzeria.
    static func map(_ obs: [LEDObservation], positions: [Int: ViewPosition], surface: SurfaceFit.Surface,
                    occupancy: SurfaceFit.Occupancy, copies: [UUID: Int], defaultCopies: Int = 2,
                    reference: [LEDKey: [SIMD3<Double>]]? = nil) -> Result? {
        // Con una mappa di riferimento che condivide abbastanza LED: ogni vista si aggancia da sola a quella
        // (o a viste già agganciate), quindi anche viste che non si vedono tra loro finiscono al posto giusto.
        let obsKeys = Set(obs.map { $0.key })
        var seeded = false
        var (poses, links) = (([Int: Pose]()), [ViewLink]())
        var source = obs
        if let reference, reference.keys.filter({ obsKeys.contains($0) }).count >= minShared {
            var r = register(obs, seed: reference)
            let linkedPoses = r.links.filter { $0.linked }.compactMap { r.poses[$0.view] }
            if !linkedPoses.isEmpty {
                seeded = true
                // Viste con pochi LED noti (es. il tetto visto dall'alto): stesso tracciamento AR delle altre, quindi
                // si prova la correzione mediana delle viste agganciate e la si tiene se i suoi punti stanno sulla carrozzeria.
                if linkedPoses.count >= 2 {
                    let phis = linkedPoses.map { $0.phi }.sorted()
                    let med = Pose(phi: phis[phis.count / 2], t: SurfaceFit.median3(linkedPoses.map { $0.t }))
                    let spread = linkedPoses.map { simd_distance($0.t, med.t) }.max() ?? 1
                    for i in r.links.indices where !r.links[i].linked && spread < 0.25 {
                        let v = r.links[i].view
                        let pts = obs.filter { $0.view == v }.compactMap { $0.point }
                        guard pts.count >= 8 else { continue }
                        let near = pts.filter { surface.fine.nearest(SurfaceFit.rot(med.phi, $0) + med.t, maxDistance: 0.08) != nil }.count
                        if Double(near) >= 0.5 * Double(pts.count) {
                            r.poses[v] = med
                            r.links[i].linked = true
                            r.links[i].byTracking = true
                            r.links[i].inliers = near
                        }
                    }
                }
                (poses, links) = (r.poses, r.links)
                source = obs.filter { r.poses[$0.view] != nil }   // le viste non agganciate non sono in coordinate auto
            }
        }
        if !seeded { (poses, links) = register(obs) }
        // Tutto nel riferimento della vista ancora (o già in coordinate auto con il riferimento).
        let moved: [LEDObservation] = source.map { o in
            let pose = poses[o.view] ?? Pose(phi: 0, t: .zero)
            var m = o
            m.point = o.point.map { SurfaceFit.rot(pose.phi, $0) + pose.t }
            m.ray = o.ray.map { Ray(origin: SurfaceFit.rot(pose.phi, $0.origin) + pose.t, direction: SurfaceFit.rot(pose.phi, $0.direction)) }
            return m
        }
        let cloud = moved.compactMap { $0.point }
        guard cloud.count >= 8 else { return nil }
        // Posizione della fotocamera per vista (dal raggio) e penalità se l'auto la mette dal lato sbagliato.
        var cams: [(SIMD3<Double>, Double)] = []
        for (v, pos) in positions {
            guard let b = pos.bearing, let o = moved.first(where: { $0.view == v && $0.ray != nil })?.ray?.origin else { continue }
            cams.append((o, b))
        }
        let penalty: SurfaceFit.Penalty? = cams.isEmpty ? nil : { phi, t in
            var p = 0.0
            for (o, b) in cams {
                let c = SurfaceFit.rot(phi, o) + t
                var d = atan2(c.z, c.x) - b
                while d > .pi { d -= 2 * .pi }
                while d < -.pi { d += 2 * .pi }
                p += max(0, abs(d) - 0.7) * 0.06
            }
            return p / Double(cams.count)
        }
        var fit: SurfaceFit.Result?
        var refMatches = 0
        if seeded {
            refMatches = links.filter { $0.linked }.map { $0.inliers }.reduce(0, +)
            // Già in coordinate auto: rifinitura libera entro 15 cm e 3°, oltre costa.
            let hold: SurfaceFit.Penalty = { phi, t in
                var d = phi
                while d > .pi { d -= 2 * .pi }
                while d < -.pi { d += 2 * .pi }
                return 0.05 * min(max(0, simd_length(t) - 0.15), 1) + 0.1 * max(0, abs(d) - 0.05)
            }
            fit = SurfaceFit.refine(scan: cloud, surface: surface, phi: 0, t: .zero, penalty: hold)
        } else if let reference, !reference.isEmpty {
            let keyed = moved.compactMap { o in o.point.map { (o.key, $0) } }.filter { reference[$0.0] != nil }
            if keyed.count >= 15, let r = solveView(keyed, reference, tolerance: 0.25), r.inliers >= max(15, keyed.count / 4) {
                refMatches = r.inliers
                // Rifinitura sulla carrozzeria: libera entro 15 cm e 3° dalla posa del riferimento, oltre costa (niente scivolamenti grandi).
                let p0 = r.pose
                let hold: SurfaceFit.Penalty = { phi, t in
                    var d = phi - p0.phi
                    while d > .pi { d -= 2 * .pi }
                    while d < -.pi { d += 2 * .pi }
                    return 0.05 * min(max(0, simd_distance(t, p0.t) - 0.15), 1) + 0.1 * max(0, abs(d) - 0.05) + (penalty?(phi, t) ?? 0)
                }
                fit = SurfaceFit.refine(scan: cloud, surface: surface, phi: p0.phi, t: p0.t, penalty: hold)
            }
        }
        if fit == nil { fit = SurfaceFit.fit(scan: cloud, surface: surface, penalty: penalty) }
        guard let fit else { return nil }
        let a = fit.alignment
        func toCar(_ p: SIMD3<Double>) -> SIMD3<Double> { a.toCar(p) }
        func dirToCar(_ d: SIMD3<Double>) -> SIMD3<Double> { a.toCar(d) - a.toCar(.zero) }
        // Raggi sulla carrozzeria.
        var hits: [LEDKey: [(SIMD3<Double>, Int, Bool)]] = [:]
        var carObs: [LEDObservation] = []
        for o in moved {
            var c = o
            c.point = o.point.map(toCar)
            c.ray = o.ray.map { Ray(origin: toCar($0.origin), direction: dirToCar($0.direction)) }
            carObs.append(c)
            if let r = c.ray, let h = SurfaceFit.cast(origin: r.origin, direction: r.direction, occupancy: occupancy, surface: surface) {
                // Se c'è anche la profondità, il punto colpito deve essere coerente (non un'altra parte davanti).
                if let p = c.point, simd_distance(p, h) > 0.35, surface.fine.nearest(p, maxDistance: 0.1) != nil { hits[o.key, default: []].append((p, o.view, false)); continue }
                hits[o.key, default: []].append((h, o.view, true))
            } else if let p = c.point, let q = surface.fine.nearest(p, maxDistance: 0.1) {
                hits[o.key, default: []].append((q.point, o.view, false))
            }
        }
        var leds: [PhysicalLED] = []
        var onSurface = 0, fromDepth = 0
        for (key, list) in hits {
            let limit = copies[key.controller] ?? defaultCopies
            var clusters: [[(SIMD3<Double>, Int, Bool)]] = []
            for h in list {
                if let i = clusters.firstIndex(where: { simd_distance(median($0.map { $0.0 }), h.0) < 0.12 }) { clusters[i].append(h) }
                else { clusters.append([h]) }
            }
            clusters.sort { a, b in
                let va = Set(a.map { $0.1 }).count, vb = Set(b.map { $0.1 }).count
                return va != vb ? va > vb : a.count > b.count
            }
            for c in clusters.prefix(limit) {
                let pos = median(c.map { $0.0 })
                let ray = c.contains { $0.2 }
                if ray { onSurface += 1 } else { fromDepth += 1 }
                let views = Set(c.map { $0.1 }).count
                leds.append(PhysicalLED(key: key, world: pos, confidence: min(1, 0.4 + 0.2 * Double(views)), views: views))
            }
        }
        leds.sort { $0.key < $1.key }
        return Result(leds: leds, observations: carObs, links: links, onSurface: onSurface, fromDepth: fromDepth, fit: fit, referenceMatches: refMatches)
    }

    /// Posizioni per indirizzo di una mappa (coordinate auto), da usare come riferimento.
    static func reference(from map: CarMap) -> [LEDKey: [SIMD3<Double>]] {
        var out: [LEDKey: [SIMD3<Double>]] = [:]
        for l in map.leds { out[l.key, default: []].append(map.carPosition(l)) }
        return out
    }

    static func median(_ pts: [SIMD3<Double>]) -> SIMD3<Double> { SurfaceFit.median3(pts) }
}

/// Generatore pseudo-casuale deterministico (risultati riproducibili).
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

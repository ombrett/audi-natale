import Foundation
import ARKit
import AVFoundation
import simd

/// Scansione 3D guidata: per ogni vista le centraline mostrano i codici binari (tutte insieme),
/// ARKit fornisce posa e (se presente il LiDAR) profondità, i LED rilevati diventano punti 3D o
/// raggi; più viste vengono combinate con `LEDReconstructor`.
final class ARScanEngine: NSObject, ObservableObject, ARSessionDelegate {
    enum Phase: Equatable {
        case idle
        case running(step: Int, total: Int, label: String)
        case processing
        case failed(String)
        var isBusy: Bool {
            switch self {
            case .running, .processing: return true
            default: return false
            }
        }
    }

    struct ViewRecord: Identifiable, Equatable {
        let id: Int
        var name: String
        var detections: Int
        var decoded: Int
        var depthPoints: Int
        var movedCm: Double
        var accepted: Bool
        var note: String
        var position: ViewPosition = .unknown
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var views: [ViewRecord] = []
    @Published private(set) var reconstructed: [ReconstructedLED] = []
    @Published private(set) var trackingText = "Avvio AR…"
    @Published private(set) var trackingGood = false
    @Published private(set) var hasDepth = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var observations: [LEDObservation] = []

    let session = ARSession()
    let hub: ControllerHub
    private var codebook: Codebook
    private var frames: [MappingPlan.Frame: GrayImage] = [:]
    private var cameraAtOn: (transform: simd_float4x4, fx: Double, fy: Double, cx: Double, cy: Double)?
    private var depthAtOn: (map: [Float], conf: [UInt8], w: Int, h: Int)?
    private var firstPosition: SIMD3<Float>?
    private var lastPosition: SIMD3<Float>?
    private var cancelled = false
    private var startedAt = Date()
    private var grab: (remaining: Int, skip: Int, images: [GrayImage], colors: [ColorImage], frame: MappingPlan.Frame, done: ([GrayImage], [ColorImage]) -> Void)?
    private var colorFrames: [MappingPlan.Frame: ColorImage] = [:]
    private var lastCaptured: GrayImage?
    private var color: RGB = .green
    private var copies: [UUID: Int] = [:]

    var settleDelay: TimeInterval = 0.6
    /// Attesa minima prima di guardare la camera con la codifica rapida.
    var fastSettle: TimeInterval = 0.15
    var brightness = 60
    var window = 6
    /// Lato lungo dell'immagine di analisi (l'immagine della camera AR è 1920×1440).
    private let analysisLong = 640

    init(hub: ControllerHub) {
        self.hub = hub
        self.codebook = hub.codebook
        super.init()
        session.delegate = self
    }

    var totalLEDs: Int { codebook.total }

    func startSession() {
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
            hasDepth = true
        }
        session.run(config, options: [])
    }

    func pauseSession() { session.pause() }

    /// Riparte da osservazioni salvate (per completare una mappa esistente).
    func resume(from map: CarMap) {
        observations = map.observations
        views = (0..<map.viewCount).map { ViewRecord(id: $0, name: "Vista \($0 + 1) (salvata)", detections: 0, decoded: 0, depthPoints: 0, movedCm: 0, accepted: true, note: "") }
        recompute()
    }

    func reset() {
        guard !phase.isBusy else { return }
        observations = []
        views = []
        reconstructed = []
        phase = .idle
    }

    // MARK: Una vista

    /// Mappa di riferimento (posizioni sull'auto per indirizzo): se c'è, ogni vista si aggancia a quella.
    var reference: [LEDKey: [SIMD3<Double>]]? { didSet { relink() } }

    /// Da dove è fatta ogni vista (serve ad appoggiare la mappa senza scambiare i lati).
    private var viewPositions: [Int: ViewPosition] = [:]
    private var pendingPosition: ViewPosition = .unknown

    func scanView(name: String, position: ViewPosition = .unknown, color: RGB, shutter: Double) {
        guard !phase.isBusy else { return }
        pendingPosition = position
        // Si scansiona con le centraline pronte: con l'auto montata a metà le altre restano fuori
        // e si aggiungono più avanti con "Completa una mappa".
        codebook = hub.scanCodebook
        guard codebook.total > 0 else {
            phase = .failed("Collega almeno una centralina prima della scansione.")
            return
        }
        guard trackingGood else {
            phase = .failed("Tracciamento AR non pronto: muovi lentamente il telefono finché diventa verde.")
            return
        }
        copies = Dictionary(uniqueKeysWithValues: hub.enabledControllers.map { ($0.id, $0.copiesPerPixel) })
        let skipped = hub.enabledControllers.filter { c in !codebook.entries.contains { $0.controller == c.id } }
        if !skipped.isEmpty { hub.log.add(.event, nil, "Scansione 3D senza: " + skipped.map { $0.name }.joined(separator: ", ") + " (non collegate)") }
        self.color = color
        cancelled = false
        frames = [:]
        colorFrames = [:]
        lastCaptured = nil
        cameraAtOn = nil
        depthAtOn = nil
        firstPosition = nil
        lastPosition = nil
        startedAt = Date()
        lockExposure(shutter)
        hub.log.add(.event, nil, "Scansione 3D vista \"\(name)\": \(codebook.total) LED, \(codebook.plan.frames.count) fotogrammi")
        step(0, name: name)
    }

    func cancel() {
        cancelled = true
        grab = nil
        hub.cancelAll()
        unlockExposure()
        if phase.isBusy { phase = .idle }
    }

    private func step(_ k: Int, name: String) {
        guard !cancelled else { return }
        let plan = codebook.plan
        guard k < plan.frames.count else { finishView(name: name); return }
        let frame = plan.frames[k]
        phase = .running(step: k + 1, total: plan.frames.count, label: frame.label)
        elapsed = Date().timeIntervalSince(startedAt)
        let since = Date()
        hub.apply(codebook.targets(for: frame, on: color), brightness: brightness, window: window)
        hub.whenIdle(since: since) { [weak self] error in
            guard let self, !self.cancelled else { return }
            if let error { self.fail(error); return }
            let done: (GrayImage?, ColorImage?) -> Void = { img, col in
                guard !self.cancelled else { return }
                guard let img else { self.fail("Fotogramma non catturato"); return }
                self.frames[frame] = img
                if let col { self.colorFrames[frame] = col }
                self.lastCaptured = img
                self.step(k + 1, name: name)
            }
            if plan.coding == .binary {
                // Robusta: attesa fissa come nelle versioni precedenti.
                DispatchQueue.main.asyncAfter(deadline: .now() + self.settleDelay) {
                    guard !self.cancelled else { return }
                    self.grab = (3, 3, [], [], frame, { imgs, cols in done(GrayImage.average(imgs), ColorImage.average(cols)) })
                }
            } else {
                // Rapida: attesa adattiva. Si guarda la camera finché l'immagine è ferma ed è cambiata
                // rispetto al fotogramma precedente (i LED hanno davvero applicato il nuovo disegno).
                DispatchQueue.main.asyncAfter(deadline: .now() + self.fastSettle) {
                    guard !self.cancelled else { return }
                    self.captureSettled(frame: frame, previous: k == 0 ? nil : self.lastCaptured,
                                        deadline: Date().addingTimeInterval(self.settleDelay + 0.6), done: done)
                }
            }
        }
    }

    /// Cattura 5 immagini: le prime 2 contro le ultime 3. Accetta se ferme e diverse dal fotogramma
    /// precedente; altrimenti riprova fino alla scadenza (poi accetta comunque, come l'attesa fissa).
    private func captureSettled(frame: MappingPlan.Frame, previous: GrayImage?, deadline: Date, done: @escaping (GrayImage?, ColorImage?) -> Void) {
        grab = (5, 1, [], [], frame, { [weak self] imgs, cols in
            guard let self, !self.cancelled else { return }
            guard imgs.count == 5, let a = GrayImage.average(Array(imgs[0..<2])), let b = GrayImage.average(Array(imgs[2..<5])) else { done(nil, nil); return }
            let still = GrayImage.relativeChange(a, b) < 0.08
            let changed = previous.map { GrayImage.relativeChange($0, b) > 0.15 } ?? true
            if (still && changed) || Date() > deadline {
                done(b, cols.count == 5 ? ColorImage.average(Array(cols[2..<5])) : nil)
            } else {
                self.captureSettled(frame: frame, previous: previous, deadline: deadline, done: done)
            }
        })
    }

    private func finishView(name: String) {
        phase = .processing
        unlockExposure()
        let plan = codebook.plan
        let frames = self.frames
        let colorFrames = self.colorFrames
        let cam = cameraAtOn
        let depth = depthAtOn
        let moved = Double(simd_distance(firstPosition ?? .zero, lastPosition ?? .zero)) * 100
        let viewIndex = (views.map { $0.id }.max() ?? -1) + 1
        let book = codebook
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let points = MappingDecoder.decode(plan: plan, frames: frames, colorFrames: colorFrames)
            var obs: [LEDObservation] = []
            var depthCount = 0
            if let cam, let size = frames[plan.poseFrame].map({ ($0.width, $0.height) }) {
                for p in points {
                    guard let g = p.index, let key = book.key(forGlobal: g) else { continue }
                    let u = p.x * Double(size.0 - 1), v = p.y * Double(size.1 - 1)
                    let dirCam = SIMD3<Double>((u - cam.cx) / cam.fx, -(v - cam.cy) / cam.fy, -1)
                    let t = cam.transform
                    let origin = SIMD3<Double>(Double(t.columns.3.x), Double(t.columns.3.y), Double(t.columns.3.z))
                    let r = simd_double3x3(columns: (
                        SIMD3<Double>(Double(t.columns.0.x), Double(t.columns.0.y), Double(t.columns.0.z)),
                        SIMD3<Double>(Double(t.columns.1.x), Double(t.columns.1.y), Double(t.columns.1.z)),
                        SIMD3<Double>(Double(t.columns.2.x), Double(t.columns.2.y), Double(t.columns.2.z))))
                    let ray = Ray(origin: origin, direction: r * dirCam)
                    var point: SIMD3<Double>?
                    if let depth {
                        let dx = min(depth.w - 1, max(0, Int(p.x * Double(depth.w - 1))))
                        let dy = min(depth.h - 1, max(0, Int(p.y * Double(depth.h - 1))))
                        let i = dy * depth.w + dx
                        let d = Double(depth.map[i])
                        if depth.conf[i] >= 1, d > 0.2, d < 8 {
                            point = origin + r * (dirCam * d)
                            depthCount += 1
                        }
                    }
                    obs.append(LEDObservation(key: key, view: viewIndex, point: point, ray: ray, weight: 1))
                }
            }
            let decoded = points.filter { $0.index != nil }.count
            DispatchQueue.main.async {
                guard let self, !self.cancelled else { return }
                let accepted = moved <= 5 && cam != nil
                let note = cam == nil ? "Posa AR assente" : (moved > 5 ? String(format: "Telefono mosso di %.0f cm: vista scartata, ripeti tenendolo fermo.", moved) : "")
                self.views.append(ViewRecord(id: viewIndex, name: name, detections: points.count, decoded: decoded,
                                             depthPoints: depthCount, movedCm: moved, accepted: accepted, note: note,
                                             position: self.pendingPosition))
                if accepted { self.viewPositions[viewIndex] = self.pendingPosition }
                if accepted { self.observations += obs }
                self.recompute()
                self.elapsed = Date().timeIntervalSince(self.startedAt)
                self.phase = .idle
                self.frames = [:]
                self.colorFrames = [:]
                self.hub.log.add(.event, nil, "Vista \"\(name)\": \(points.count) punti, \(decoded) decodificati, \(depthCount) con profondità, spostamento \(Int(moved)) cm\(accepted ? "" : " — scartata")")
            }
        }
    }

    func removeView(_ id: Int) {
        guard !phase.isBusy else { return }
        observations.removeAll { $0.view == id }
        views.removeAll { $0.id == id }
        recompute()
    }

    private func recompute() {
        relink()
        let obs = observations
        let maxCopies = max(copies.values.max() ?? 2, 1)
        let result = LEDReconstructor.reconstruct(obs, maxCopies: maxCopies)
        reconstructed = result.filter { r in
            // Rispetta le copie configurate per ogni centralina.
            let limit = copies[r.key.controller] ?? maxCopies
            return result.filter { $0.key == r.key }.firstIndex(of: r).map { $0 < limit } ?? true
        }
    }

    /// Aggancio delle viste tramite i LED in comune: aggiorna la nota di ogni vista (come le Twinkly, che chiedono
    /// di includere sempre una parte già scansionata).
    private func relink() {
        let links = MultiViewMapper.register(observations, seed: (reference?.count ?? 0) >= MultiViewMapper.minShared ? reference : nil).links
        for l in links {
            guard let i = views.firstIndex(where: { $0.id == l.view && $0.accepted }) else { continue }
            views[i].note = l.note
        }
    }

    /// Mappa pronta da salvare, calcolata in background (aggancio viste, appoggio sul modello, raggi sulla carrozzeria).
    func makeMapAsync(name: String, reference: CarMap? = nil, completion: @escaping (CarMap) -> Void) {
        let obs = observations
        let ref = reference.map { MultiViewMapper.reference(from: $0) }
        let positions = viewPositions
        let copies = self.copies
        let url = CarSurface.modelURL
        let fallback = { self.makeMap(name: name) }
        let viewCount = views.filter { $0.accepted }.count
        let reference = self.reference
        DispatchQueue.global(qos: .userInitiated).async {
            if let grid = CarSurface.shared.grid(url), let occ = CarSurface.shared.occupancy(url),
               let r = MultiViewMapper.map(obs, positions: positions, surface: grid, occupancy: occ, copies: copies, reference: ref) {
                var map = CarMap(name: name, leds: r.leds)
                map.alignment = CarAlignment()
                map.observations = r.observations
                map.viewCount = viewCount
                map.alignmentInfo = "Mappatura multi-vista: " + r.summary
                DispatchQueue.main.async { completion(map) }
            } else {
                DispatchQueue.main.async { completion(fallback()) }
            }
        }
    }

    /// Mappa pronta da salvare (metodo precedente: ricostruzione per profondità + allineamento).
    func makeMap(name: String) -> CarMap {
        let leds = reconstructed.map { PhysicalLED(key: $0.key, world: $0.position, confidence: $0.confidence, views: $0.views) }
        var map = CarMap(name: name, leds: leds)
        map.alignment = AutoAlign.fit(leds.map { $0.world })
        // Si provano tutti gli allineamenti e si tiene quello che appoggia meglio i LED sulla carrozzeria
        // (prima il progetto vinceva sempre se "buono", e se l'appoggio falliva restava quello per forma).
        let world = leds.map { $0.world }
        let grid = CarSurface.shared.grid(CarSurface.modelURL)
        func cost(_ a: CarAlignment) -> Double {
            guard let grid else { return 0.15 }
            return SurfaceFit.surfaceCost(world.map { a.toCar($0) }, grid)
        }
        var candidates: [(alignment: CarAlignment, info: String, cost: Double)] = [
            (map.alignment, "Allineamento per forma: controlla davanti/dietro con \"Allinea al modello\".", cost(map.alignment))
        ]
        if let fit = ProjectLayout.register(map, controllers: hub.controllers), fit.isGood {
            candidates.append((fit.alignment, "Allineata al progetto automaticamente: " + fit.summary, cost(fit.alignment)))
        }
        if let grid, let s = SurfaceFit.fit(scan: world, surface: grid,
                                            prior: ProjectLayout.designPoints(controllers: hub.controllers).flatMap { SurfaceFit.designPrior(keys: leds.map { $0.key }, design: $0) }) {
            let info = s.isGood ? "Allineata alla carrozzeria: " + s.summary
                                : "Allineata alla carrozzeria, da controllare (" + s.summary + "): verifica con \"Allinea al modello\"."
            candidates.append((s.alignment, info, cost(s.alignment)))
        }
        if let best = candidates.min(by: { $0.cost < $1.cost }) {
            map.alignment = best.alignment
            map.alignmentInfo = best.info
        }
        map.observations = observations
        map.viewCount = views.filter { $0.accepted }.count
        return map
    }

    private func fail(_ reason: String) {
        unlockExposure()
        grab = nil
        phase = .failed(reason)
        hub.log.add(.error, nil, "Scansione 3D: \(reason)")
    }

    // MARK: Esposizione

    private func lockExposure(_ shutter: Double) {
        guard let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              (try? dev.lockForConfiguration()) != nil else { return }
        let f = dev.activeFormat
        let s = min(max(shutter, CMTimeGetSeconds(f.minExposureDuration)), CMTimeGetSeconds(f.maxExposureDuration))
        if dev.isExposureModeSupported(.custom) {
            dev.setExposureModeCustom(duration: CMTimeMakeWithSeconds(s, preferredTimescale: 1_000_000),
                                      iso: min(max(f.minISO * 2, f.minISO), f.maxISO), completionHandler: nil)
        }
        if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
        dev.unlockForConfiguration()
    }

    private func unlockExposure() {
        guard let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              (try? dev.lockForConfiguration()) != nil else { return }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
        dev.unlockForConfiguration()
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        switch camera.trackingState {
        case .normal:
            trackingGood = true
            trackingText = "Tracciamento AR ok"
        case .notAvailable:
            trackingGood = false
            trackingText = "Tracciamento AR non disponibile"
        case .limited(let reason):
            trackingGood = false
            switch reason {
            case .excessiveMotion: trackingText = "Movimento troppo rapido"
            case .insufficientFeatures: trackingText = "Inquadra superfici con più dettagli"
            case .initializing: trackingText = "Inizializzazione: muovi lentamente il telefono"
            case .relocalizing: trackingText = "Rilocalizzazione…"
            @unknown default: trackingText = "Tracciamento limitato"
            }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        trackingGood = false
        trackingText = "Errore AR: \(error.localizedDescription)"
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard var g = grab else { return }
        let t = frame.camera.transform
        let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        if firstPosition == nil { firstPosition = pos }
        lastPosition = pos
        if g.skip > 0 { g.skip -= 1; grab = g; return }
        let img: (image: GrayImage, factor: Double)
        if codebook.plan.needsColor, let c = colorImage(frame.capturedImage) {
            g.colors.append(c.image)
            img = (c.image.gray, c.factor)
        } else if let l = luminance(frame.capturedImage) {
            img = l
        } else { grab = nil; g.done([], []); return }
        g.images.append(img.image)
        if g.frame == codebook.plan.poseFrame && cameraAtOn == nil {
            let k = frame.camera.intrinsics
            let f = img.factor
            cameraAtOn = (t, Double(k[0][0]) / f, Double(k[1][1]) / f, Double(k[2][0]) / f, Double(k[2][1]) / f)
            if let depth = frame.sceneDepth { depthAtOn = copyDepth(depth) }
        }
        g.remaining -= 1
        if g.remaining <= 0 {
            grab = nil
            g.done(g.images, g.colors)
        } else {
            grab = g
        }
    }

    /// Immagine RGB ridotta dall'YCbCr della camera (piano Y + piano CbCr a metà risoluzione, full range).
    private func colorImage(_ buffer: CVPixelBuffer) -> (image: ColorImage, factor: Double)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let cw = CVPixelBufferGetWidthOfPlane(buffer, 1), ch = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let f = max(1, max(w, h) / analysisLong)
        let ow = w / f, oh = h / f
        let yp = yBase.assumingMemoryBound(to: UInt8.self), cp = cBase.assumingMemoryBound(to: UInt8.self)
        var r = [Float](repeating: 0, count: ow * oh), g = r, b = r
        let norm = 1 / Float(f * f)
        let cf = max(1, f / 2)
        for oy in 0..<oh {
            for ox in 0..<ow {
                var acc: Float = 0
                for dy in 0..<f {
                    let row = yp + (oy * f + dy) * yRow + ox * f
                    for dx in 0..<f { acc += Float(row[dx]) }
                }
                let yv = acc * norm
                var cb: Float = 0, cr: Float = 0
                let cy0 = min(ch - cf, oy * f / 2), cx0 = min(cw - cf, ox * f / 2)
                for dy in 0..<cf {
                    let row = cp + (cy0 + dy) * cRow + cx0 * 2
                    for dx in 0..<cf { cb += Float(row[2 * dx]); cr += Float(row[2 * dx + 1]) }
                }
                let cn = 1 / Float(cf * cf)
                cb = cb * cn - 128; cr = cr * cn - 128
                let i = oy * ow + ox
                r[i] = min(255, max(0, yv + 1.402 * cr))
                g[i] = min(255, max(0, yv - 0.344136 * cb - 0.714136 * cr))
                b[i] = min(255, max(0, yv + 1.772 * cb))
            }
        }
        return (ColorImage(width: ow, height: oh, r: r, g: g, b: b), Double(f))
    }

    /// Piano Y (luminanza) dell'immagine YCbCr, ridotto con media a blocchi.
    private func luminance(_ buffer: CVPixelBuffer) -> (image: GrayImage, factor: Double)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) >= 1, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let f = max(1, max(w, h) / analysisLong)
        let ow = w / f, oh = h / f
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var out = [Float](repeating: 0, count: ow * oh)
        let norm = 1 / Float(f * f)
        for oy in 0..<oh {
            for ox in 0..<ow {
                var acc: Float = 0
                for dy in 0..<f {
                    let r = ptr + (oy * f + dy) * row + ox * f
                    for dx in 0..<f { acc += Float(r[dx]) }
                }
                out[oy * ow + ox] = acc * norm
            }
        }
        return (GrayImage(width: ow, height: oh, pixels: out), Double(f))
    }

    private func copyDepth(_ d: ARDepthData) -> (map: [Float], conf: [UInt8], w: Int, h: Int)? {
        let m = d.depthMap
        CVPixelBufferLockBaseAddress(m, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(m, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(m) else { return nil }
        let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m), row = CVPixelBufferGetBytesPerRow(m)
        var map = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let r = (base + y * row).assumingMemoryBound(to: Float32.self)
            for x in 0..<w { map[y * w + x] = r[x] }
        }
        var conf = [UInt8](repeating: 2, count: w * h)
        if let c = d.confidenceMap {
            CVPixelBufferLockBaseAddress(c, .readOnly)
            if let cb = CVPixelBufferGetBaseAddress(c) {
                let crow = CVPixelBufferGetBytesPerRow(c)
                for y in 0..<min(h, CVPixelBufferGetHeight(c)) {
                    let r = (cb + y * crow).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<min(w, CVPixelBufferGetWidth(c)) { conf[y * w + x] = r[x] }
                }
            }
            CVPixelBufferUnlockBaseAddress(c, .readOnly)
        }
        return (map, conf, w, h)
    }
}

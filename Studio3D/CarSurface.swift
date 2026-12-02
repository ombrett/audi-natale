import Foundation

/// Superficie esterna del modello 3D (punti campionati ogni 1,5 cm) per allineare le scansioni, anche parziali.
/// Usa il modello GLB in uso (importato o di progetto); si costruisce una volta, in background.
final class CarSurface {
    static let shared = CarSurface()
    private var cache: (url: URL, grid: SurfaceFit.Surface)?
    private var occCache: (url: URL, occ: SurfaceFit.Occupancy)?
    private let lock = NSLock()

    static var modelURL: URL? {
        let store = CarModelStore()
        if let u = store.importedURL, u.pathExtension.lowercased() == "glb" { return u }
        return CarModelStore.projectModelURL
    }

    /// Griglia della superficie (lenta la prima volta: chiamare fuori dal thread principale).
    func grid(_ url: URL?) -> SurfaceFit.Surface? {
        guard let url else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let c = cache, c.url == url { return c.grid }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let model = try? GLTFModel.load(data, skipNode: CarModelFactory.isLEDMarker) else { return nil }
        // Solo dove un LED può stare: niente vetri, fari, ruote (così l'appoggio e i raggi non finiscono sul vetro).
        var exterior = model.parts.filter { p in
            guard let m = p.material, model.materials.indices.contains(m) else { return true }
            return SurfaceFit.isLEDSurface(material: model.materials[m].name)
        }
        if exterior.isEmpty { exterior = model.parts }
        let pts = SurfaceFit.sample(triangles: exterior.map { ($0.positions, $0.indices) })
        let g = SurfaceFit.Surface(pts)
        cache = (url, g)
        occCache = (url, SurfaceFit.Occupancy(pts))
        return g
    }

    /// Voxel della superficie per tracciare i raggi (costruiti insieme alla griglia).
    func occupancy(_ url: URL?) -> SurfaceFit.Occupancy? {
        guard grid(url) != nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        return occCache?.url == url ? occCache?.occ : nil
    }

    /// Allinea in background e restituisce sul thread principale.
    func fit(_ map: CarMap, controllers: [ControllerConfig] = [], completion: @escaping (SurfaceFit.Result?) -> Void) {
        let world = map.leds.map { $0.world }
        let prior = ProjectLayout.designPoints(controllers: controllers).flatMap { SurfaceFit.designPrior(keys: map.leds.map { $0.key }, design: $0) }
        let url = Self.modelURL
        DispatchQueue.global(qos: .userInitiated).async {
            let r = self.grid(url).flatMap { SurfaceFit.fit(scan: world, surface: $0, prior: prior) }
            DispatchQueue.main.async { completion(r) }
        }
    }

    /// Indici dei punti lontani dalla carrozzeria con l'allineamento attuale della mappa.
    func offSurface(_ map: CarMap, completion: @escaping ([UUID]) -> Void) {
        let leds = map.leds
        let url = Self.modelURL
        DispatchQueue.global(qos: .utility).async {
            guard let g = self.grid(url) else { DispatchQueue.main.async { completion([]) }; return }
            let ids = leds.filter { (g.fine.nearest(map.carPosition($0), maxDistance: 0.5)?.distance ?? .infinity) > SurfaceFit.onSurface }.map { $0.id }
            DispatchQueue.main.async { completion(ids) }
        }
    }
}

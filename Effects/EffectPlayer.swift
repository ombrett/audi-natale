import Foundation
import QuartzCore

/// Riproduce un programma (o una playlist) con il motore effetti.
/// Anteprima: solo calcolo e visualizzazione 3D. Live: ogni fotogramma calcolato viene anche
/// inviato alle centraline; il fotogramma successivo parte quando tutte hanno confermato, quindi
/// la frequenza reale è quella che il collegamento BLE consente (mostrata in `liveFPS`).
final class EffectPlayer: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case preview = "Anteprima"
        case live = "Live"
        var id: String { rawValue }
    }

    @Published var mode: Mode = .preview { didSet { if oldValue != mode { modeChanged() } } }
    @Published private(set) var isPlaying = false
    @Published private(set) var program: EffectProgram?
    @Published private(set) var playlist: Playlist?
    @Published private(set) var playlistIndex = 0
    /// Colori correnti (anteprima) o dell'ultimo fotogramma inviato (live).
    @Published private(set) var colors: [LEDKey: RGB] = [:]
    @Published private(set) var liveFPS: Double?
    @Published private(set) var lastFrameSeconds: Double?
    @Published private(set) var liveStatus: String?
    /// Animazione pre-calcolata in riproduzione (pacchetto effetti), alternativa al programma.
    /// Animazione adattiva in riproduzione (60 preset calcolati sui punti della mappa attiva).
    @Published private(set) var clip: AdaptiveEffects.Preset?
    @Published var clipSettings = FramePack.Settings()
    /// Orologio dell'animazione: accumula tempo × velocità; la pausa conserva la posizione.
    /// Aprire l'inspector o cambiare schermata non lo tocca.
    private var clock = PlaybackClock()
    /// Posizione corrente in secondi (per il trasporto e le verifiche).
    @Published private(set) var playhead: Double = 0
    private var lastTick = CACurrentMediaTime()
    /// Come si sceglie l'unico RGB di un indirizzo a Y.
    enum ShareMode: String, CaseIterable, Identifiable {
        case adaptiveY = "Adaptive Y"
        case classic = "Classico · più luminosa"
        var id: String { rawValue }
    }
    @Published var shareMode: ShareMode = ShareMode(rawValue: UserDefaults.standard.string(forKey: "shareMode") ?? "") ?? .adaptiveY {
        didSet { UserDefaults.standard.set(shareMode.rawValue, forKey: "shareMode") }
    }
    /// Analisi Adaptive Y della mappa attiva (piani per indirizzo e varianti).
    weak var yStore: AdaptiveYStore? { didSet { yStore?.attach(adaptive) } }
    /// Centraline usate dall'anteprima: configurate + quelle citate dalla mappa (lavoro offline).
    @Published private(set) var effectiveControllers: [ControllerConfig] = []
    /// Campioni della mappa attiva per le animazioni adattive (zone dal progetto o dal punto di progetto più vicino).
    @Published private(set) var adaptive: AdaptiveEffects.Engine?
    private var map: CarMap?

    let hub: ControllerHub
    let library: EffectLibrary
    private var context: EffectContext?
    private var controllers: [ControllerConfig] = []
    private var displayTimer: Timer?
    private var startTime = CACurrentMediaTime()
    private var itemStart = CACurrentMediaTime()
    /// Comandi massimi per centralina per fotogramma Live (0 = fotogramma completo): più basso = più fluido.
    var frameBudget = 30

    /// Comandi al secondo misurati, sommati su tutte le centraline pronte (ultimo invio di ciascuna).
    var commandsPerSecond: Double { hub.orderedLinks.filter { $0.isReady }.compactMap { $0.lastRate }.reduce(0, +) }

    private var liveRunning = false {
        // Con lo schermo bloccato iOS sospenderebbe l'app: mentre si invia all'auto la si tiene viva.
        didSet {
            guard liveRunning != oldValue else { return }
            if liveRunning { BackgroundKeepAlive.shared.start() } else { BackgroundKeepAlive.shared.stop() }
        }
    }
    private var frameTimes: [Double] = []
    var brightness = 60
    var window = 6

    init(hub: ControllerHub, library: EffectLibrary) {
        self.hub = hub
        self.library = library
    }

    func setMap(_ map: CarMap?) {
        context = map.map { EffectContext(points: $0.effectPoints) }
        controllers = hub.controllers
        self.map = map
        effectiveControllers = ControllerResolver.effective(hub.controllers, map: map)
        adaptive = map.flatMap { $0.adaptiveEngine(controllers: effectiveControllers, design: ProjectLayout.bundled?.points) }
        yStore?.attach(adaptive)
        if !isPlaying, let program { renderPreview(program, at: 0) }
    }

    var hasMap: Bool { context?.points.isEmpty == false }

    var time: Double { clock.position }

    /// C'è qualcosa da riprendere dopo una pausa.
    var hasContent: Bool { clip != nil || program != nil }
    var isPaused: Bool { hasContent && !isPlaying }
    /// Durata del preset adattivo in riproduzione (nil per programmi e playlist, che non finiscono).
    var duration: Double? { clip?.duration }

    // MARK: Controllo

    func play(_ p: EffectProgram) {
        clip = nil
        playlist = nil
        program = p
        start()
    }

    func play(_ pl: Playlist) {
        guard let first = pl.items.first, let p = library.program(first.programID) else { return }
        clip = nil
        playlist = pl
        playlistIndex = 0
        program = p
        start()
    }

    /// Riproduce una delle 60 animazioni adattive.
    func play(clip p: AdaptiveEffects.Preset) {
        playlist = nil
        clip = p
        start()
    }

    /// Aggiorna il programma in riproduzione senza ripartire (modifiche dall'editor).
    func update(_ p: EffectProgram) {
        program = p
        if !isPlaying && clip == nil { renderPreview(p, at: time) }
    }

    /// Fotogramma corrente dell'animazione adattiva, per pixel logico.
    private func clipColors() -> [LEDKey: RGB]? {
        guard let clip, let adaptive else { return nil }
        let rows = reproducibleRows(clip, engine: adaptive, elapsed: clock.position).map { $0.map { FramePack.adjust($0, clipSettings) } }
        return FramePack.keyed(rows, controllers: effectiveControllers)
    }

    /// Ciò che le centraline possono davvero mostrare: un RGB per indirizzo (stesso calcolo per anteprima e Live).
    private func reproducibleRows(_ clip: AdaptiveEffects.Preset, engine: AdaptiveEffects.Engine, elapsed: Double) -> [[RGB]] {
        let base = AdaptiveEffects.preset(AdaptiveYStore.baseID(clip.id)) ?? clip
        let analysis = yStore?.analysis(for: clip.id)
        let params = AdaptiveYStore.isVariant(clip.id) ? (analysis?.params ?? .identity) : .identity
        switch shareMode {
        case .classic where params.isIdentity:
            return engine.frame(base, elapsed: elapsed)
        case .classic:
            return AdaptiveY.frame(engine, base, elapsed: elapsed, params: params, strategy: { _ in .brightest })
        case .adaptiveY:
            return AdaptiveY.frame(engine, base, elapsed: elapsed, params: params,
                                   strategy: { analysis?.strategy($0) ?? .highlightWeighted })
        }
    }

    /// Per l'inspector: colore ideale di ogni copia fisica dell'indirizzo (ordine dei punti della mappa),
    /// strategia usata e conflitto percepito in questo istante.
    func twinInfo(_ key: LEDKey) -> (ideal: [RGB], strategy: AdaptiveY.Strategy?, conflict: Double)? {
        guard let clip, let adaptive, let ci = effectiveControllers.firstIndex(where: { $0.id == key.controller }),
              adaptive.addresses.indices.contains(ci), adaptive.addresses[ci].indices.contains(key.pixel) else { return nil }
        let base = AdaptiveEffects.preset(AdaptiveYStore.baseID(clip.id)) ?? clip
        let analysis = yStore?.analysis(for: clip.id)
        let params = AdaptiveYStore.isVariant(clip.id) ? (analysis?.params ?? .identity) : .identity
        let u = AdaptiveEffects.Engine.phase(base, elapsed: clock.position)
        let cs = adaptive.addresses[ci][key.pixel].map { base.effect(u, params.apply($0)) }
        let g = AdaptiveY.offsets(adaptive)[ci] + key.pixel
        let strategy: AdaptiveY.Strategy? = cs.count < 2 ? nil : (shareMode == .classic ? .brightest : (analysis?.strategy(g) ?? .highlightWeighted))
        return (cs.map { FramePack.adjust(RGB(r: UInt8($0.x), g: UInt8($0.y), b: UInt8($0.z)), clipSettings) }, strategy, AdaptiveY.conflict(cs))
    }

    func stop() {
        isPlaying = false
        clock.pause()
        displayTimer?.invalidate()
        liveRunning = false
        hub.cancelAll()
    }

    /// Pausa: ferma anteprima e invio, conserva preset e posizione.
    func pause() { stop() }

    /// Riprende dallo stesso punto.
    func resume() {
        guard hasContent, !isPlaying else { return }
        clock.resume()
        run()
    }

    private func start() {
        startTime = CACurrentMediaTime()
        itemStart = startTime
        clock.start()
        playhead = 0
        run()
    }

    private func run() {
        lastTick = CACurrentMediaTime()
        isPlaying = true
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        if mode == .live { startLive() }
    }

    private func modeChanged() {
        if mode == .live {
            if isPlaying { startLive() }
        } else {
            liveRunning = false
            liveFPS = nil
            liveStatus = nil
        }
    }

    private func tick() {
        guard isPlaying else { return }
        let now = CACurrentMediaTime()
        let dt = min(now - lastTick, 0.5)
        lastTick = now
        clock.speed = clip != nil ? clipSettings.clamped.speed : 1
        clock.advance(dt)
        playhead = clock.position
        if clip != nil {
            if mode == .preview, let c = clipColors() { colors = c }
            return
        }
        guard let program else { return }
        advancePlaylistIfNeeded()
        if mode == .preview { renderPreview(program, at: time) }
    }

    private func advancePlaylistIfNeeded() {
        guard let pl = playlist, !pl.items.isEmpty else { return }
        let item = pl.items[playlistIndex % pl.items.count]
        if CACurrentMediaTime() - itemStart >= item.seconds {
            playlistIndex = (playlistIndex + 1) % pl.items.count
            itemStart = CACurrentMediaTime()
            if let p = library.program(pl.items[playlistIndex].programID) { program = p }
        }
    }

    private func renderPreview(_ p: EffectProgram, at t: Double) {
        guard let context else { colors = [:]; return }
        colors = EffectEngine.render(p, context: context, time: t)
    }

    // MARK: Live

    var liveReady: Bool { !hub.readyLinks.isEmpty }

    private func startLive() {
        guard !liveRunning else { return }
        guard liveReady else { liveStatus = "Nessuna centralina pronta: collegale dalla schermata Centraline."; return }
        guard context != nil else { liveStatus = "Serve una mappa salvata."; return }
        liveRunning = true
        frameTimes = []
        liveStatus = nil
        sendNextFrame()
    }

    private func sendNextFrame() {
        guard liveRunning, isPlaying, mode == .live else { liveRunning = false; return }
        let frame: [LEDKey: RGB]
        if clip != nil, let c = clipColors() {
            frame = c
        } else if let program, let context {
            frame = EffectEngine.render(program, context: context, time: time)
        } else { liveRunning = false; return }
        colors = frame   // il modello mostra esattamente ciò che viene inviato
        let targets = FrameSplitter.split(frame, controllers: hub.controllers)
        let since = Date()
        let began = CACurrentMediaTime()
        hub.apply(targets, brightness: brightness, window: window, budget: frameBudget > 0 ? frameBudget : nil)
        hub.whenIdle(since: since, timeout: 30) { [weak self] error in
            guard let self else { return }
            if let error {
                self.liveStatus = "Live interrotto: \(error)"
                self.liveRunning = false
                return
            }
            let dt = CACurrentMediaTime() - began
            self.lastFrameSeconds = dt
            self.frameTimes.append(dt)
            if self.frameTimes.count > 10 { self.frameTimes.removeFirst() }
            let avg = self.frameTimes.reduce(0, +) / Double(self.frameTimes.count)
            self.liveFPS = avg > 0 ? 1 / avg : nil
            // Minimo 0,15 s tra fotogrammi per non saturare le centraline.
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, 0.15 - dt)) { self.sendNextFrame() }
        }
    }

    /// Applica un'unica volta i colori attuali alle centraline (disegno statico).
    func sendOnce(_ colors: [LEDKey: RGB], completion: @escaping (String?) -> Void) {
        guard liveReady else { completion("Nessuna centralina pronta"); return }
        let since = Date()
        hub.apply(FrameSplitter.split(colors, controllers: hub.controllers), brightness: brightness, window: window)
        hub.whenIdle(since: since, completion: completion)
    }
}

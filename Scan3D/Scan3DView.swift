import SwiftUI
import ARKit
import SceneKit

/// Vista AR con i LED già ricostruiti come punti nello spazio.
struct ARPreview: UIViewRepresentable {
    let session: ARSession
    var points: [SIMD3<Float>]
    var colors: [SIMD4<Float>]

    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView()
        v.session = session
        v.automaticallyUpdatesLighting = true
        v.scene = SCNScene()
        v.scene.rootNode.addChildNode(context.coordinator.node)
        return v
    }

    func updateUIView(_ v: ARSCNView, context: Context) {
        guard context.coordinator.count != points.count else { return }
        context.coordinator.count = points.count
        context.coordinator.node.geometry = points.isEmpty ? nil : LEDPointCloud.geometry(positions: points, colors: colors, pointSize: 14)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { let node = SCNNode(); var count = -1 }
}

struct Scan3DView: View {
    @EnvironmentObject var hub: ControllerHub

    var body: some View {
        Scan3DScreen(hub: hub)
    }
}

struct Scan3DScreen: View {
    @EnvironmentObject var hub: ControllerHub
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var carMaps: CarMapStore
    @StateObject var engine: ARScanEngine
    @State private var viewName = ""
    @State private var shutterIndex = 1
    @State private var colorIndex = 0
    @State private var coding = MappingPlan.Coding.preferred
    @State private var mapName = ""
    @State private var saved: String?
    @State private var showSave = false
    @State private var position: ViewPosition = .unknown
    @State private var saving = false
    @State private var referenceID: UUID?

    private let suggestions = ["Davanti", "Anteriore sinistro", "Lato sinistro", "Posteriore sinistro",
                               "Dietro", "Posteriore destro", "Lato destro", "Anteriore destro", "Dall'alto"]
    private let shutters: [(String, Double)] = [("1/1000", 1.0 / 1000), ("1/500", 1.0 / 500), ("1/250", 1.0 / 250), ("1/125", 1.0 / 125)]
    private let colors: [(String, RGB)] = [("Verde", .green), ("Bianco", RGB(r: 255, g: 255, b: 255)), ("Blu", .blue)]

    init(hub: ControllerHub) {
        _engine = StateObject(wrappedValue: ARScanEngine(hub: hub))
    }

    private var nextSuggestion: String {
        let done = Set(engine.views.filter { $0.accepted }.map { $0.name })
        return suggestions.first { !done.contains($0) } ?? "Vista libera \(engine.views.count + 1)"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                arCard
                controlCard
                coverageCard
                viewsCard
                tipsCard
                NavigationLink { ScanView() } label: {
                    Label("Scansione 2D rapida (una centralina, senza AR)", systemImage: "camera.viewfinder")
                        .font(.subheadline)
                }
                .padding(.bottom, 8)
            }
            .padding()
        }
        .screenBackground()
        .navigationTitle("Scansione LED")
        .onAppear {
            engine.brightness = settings.diyBrightness
            engine.window = settings.sendWindow
            engine.startSession()
            if viewName.isEmpty { viewName = nextSuggestion }
            if referenceID == nil, let a = carMaps.active, a.isMeasured { referenceID = a.id; engine.reference = MultiViewMapper.reference(from: a) }
        }
        .onDisappear {
            engine.cancel()
            engine.pauseSession()
        }
        .alert("Salva mappa", isPresented: $showSave) {
            TextField("Nome", text: $mapName)
            Button("Salva") { saveMap() }
            Button("Annulla", role: .cancel) {}
        } message: {
            Text("\(engine.reconstructed.count) LED fisici ricostruiti. L'allineamento al modello si regola nella Mappa 3D.")
        }
    }

    // MARK: Card

    private var arCard: some View {
        Card(title: "Inquadratura AR", systemImage: "arkit") {
            let pts = engine.reconstructed.map { SIMD3<Float>(Float($0.position.x), Float($0.position.y), Float($0.position.z)) }
            let cols = engine.reconstructed.map { r -> SIMD4<Float> in
                let tint = hub.config(r.key.controller)?.tint ?? 0
                return LEDPointCloud.color(ControllerPalette.rgb(tint))
            }
            ARPreview(session: engine.session, points: pts, colors: cols)
                .frame(height: 380)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            HStack(spacing: 8) {
                StatusDot(color: engine.trackingGood ? Theme.ok : Theme.warning, pulsing: !engine.trackingGood)
                Text(engine.trackingText).font(.caption)
                Spacer()
                Badge(text: engine.hasDepth ? "LIDAR: PROFONDITÀ" : "SENZA LIDAR: TRIANGOLAZIONE", color: engine.hasDepth ? Theme.ok : Theme.accent)
            }
            Text("I punti colorati sono i LED già localizzati nello spazio, con il colore della loro centralina.")
                .font(.caption2).foregroundStyle(Theme.textSecondary)
        }
    }

    /// LED da vedere: dalla mappa di riferimento se scelta, altrimenti dal progetto (solo centraline collegate).
    private var guideTargets: [(LEDKey, SIMD3<Double>)] {
        let ready = Set(hub.readyEnabled.map { $0.id })
        if let ref = engine.reference, !ref.isEmpty {
            return ref.flatMap { k, ps in ready.isEmpty || ready.contains(k.controller) ? ps.map { (k, $0) } : [] }
        }
        let ctrls = ready.isEmpty ? hub.controllers : hub.controllers.filter { ready.contains($0.id) }
        return (ProjectLayout.designPoints(controllers: ctrls) ?? []).map { ($0.key, $0.position) }
    }
    private var donePositions: Set<ViewPosition> { Set(engine.views.filter { $0.accepted }.map { $0.position }) }
    private var seenKeys: Set<LEDKey> { Set(engine.observations.map { $0.key }) }
    private var guideSuggestions: [ScanGuide.Suggestion] { ScanGuide.suggestions(targets: guideTargets, seen: seenKeys, done: donePositions) }
    private var guideNext: ScanGuide.Suggestion? { ScanGuide.next(targets: guideTargets, seen: seenKeys, done: donePositions) }

    private var controlCard: some View {
        Card(title: "Vista successiva", systemImage: "figure.walk.motion") {
            ScanGuideView(suggestions: guideSuggestions, next: guideNext, done: donePositions, selected: $position)
            if let n = guideNext {
                Text("Consigliata: **\(n.position.label)** — \(n.toSee) LED ancora da vedere\(n.known > 0 ? ", \(n.known) già visti per agganciarla" : "").")
                    .font(.caption)
                Text(ScanGuide.instructions(n.position)).font(.caption).foregroundStyle(Theme.textSecondary)
                if position != n.position {
                    Button("Vado lì: \(n.position.label)") { position = n.position }.buttonStyle(AccentButtonStyle(filled: false))
                }
            } else if !engine.views.isEmpty {
                Label("Tutte le parti sono state viste: puoi salvare.", systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(Theme.ok)
            }
            Picker("Da dove inquadri?", selection: $position) {
                ForEach(ViewPosition.allCases) { Text($0 == .unknown ? "Scegli da dove inquadri…" : $0.label).tag($0) }
            }
            .pickerStyle(.menu)
            Text(position == .unknown
                 ? "Indica dove sei DAVVERO rispetto all'auto (guardandola): serve a non scambiare destra e sinistra."
                 : "Mettiti \(position.label.lowercased()) a 2–4 m, telefono fermo. Inquadra anche un pezzo già scansionato: le viste si agganciano tra loro con i LED in comune.")
                .font(.caption).foregroundStyle(position == .unknown ? Theme.warning : Theme.textSecondary)
            Picker("Scatto", selection: $shutterIndex) {
                ForEach(shutters.indices, id: \.self) { Text(shutters[$0].0).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Colore", selection: $colorIndex) {
                ForEach(colors.indices, id: \.self) { Text(colors[$0].0).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Codifica", selection: $coding) {
                ForEach(MappingPlan.Coding.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(engine.phase.isBusy)
            .onChange(of: coding) { MappingPlan.Coding.preferred = $0 }
            switch engine.phase {
            case .running(let step, let total, let label):
                ProgressView(value: Double(step - 1), total: Double(total)).tint(Theme.accent)
                Text("Fotogramma \(step)/\(total): \(label) · \(Int(engine.elapsed)) s").font(Theme.monoSmall)
                Button("Annulla vista") { engine.cancel() }.buttonStyle(AccentButtonStyle(color: Theme.danger, filled: false))
            case .processing:
                Label("Analisi e ricostruzione…", systemImage: "cpu").font(.subheadline)
            default:
                Button {
                    saved = nil
                    engine.scanView(name: position.label, position: position,
                                    color: colors[colorIndex].1, shutter: shutters[shutterIndex].1)
                } label: { Label("Scansiona questa vista", systemImage: "camera.metering.matrix") }
                    .buttonStyle(AccentButtonStyle())
                    .enabled(!hub.readyEnabled.isEmpty && engine.trackingGood && position != .unknown)
                if case .failed(let reason) = engine.phase { Text(reason).font(.caption).foregroundStyle(Theme.danger) }
                if hub.readyEnabled.isEmpty {
                    Text("Collega almeno una centralina (sezione Centraline).").font(.caption).foregroundStyle(Theme.warning)
                } else if !hub.allReady {
                    let missing = hub.enabledControllers.filter { c in !hub.readyEnabled.contains { $0.id == c.id } }.map { $0.name }
                    Text("Auto montata in parte: si scansionano solo le centraline collegate. Escluse: \(missing.joined(separator: ", ")). Le aggiungi dopo con \"Completa una mappa\".")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            let book = Codebook(controllers: hub.controllers, only: Set(hub.readyEnabled.map { $0.id }), coding: coding)
            let secs = book.plan.estimatedSeconds(settle: coding == .binary ? 0.75 : 0.4)
            Text("\(book.total) pixel su \(book.entries.count) centraline → \(book.plan.frames.count) fotogrammi per vista, tutte le centraline insieme (circa \(Int(secs.rounded())) s).")
                .font(.caption2).foregroundStyle(Theme.textSecondary)
            Text(coding == .color
                 ? "Colori: ogni LED si accende in \(book.plan.weight) fotogrammi su \(book.plan.bits), in rosso, verde o blu: meno fotogrammi. Da provare: se trova pochi punti usa Rapida."
                 : coding == .sparse
                 ? "Rapida: ogni LED si accende in \(book.plan.weight) fotogrammi su \(book.plan.bits), pochi LED accesi per volta e attesa adattiva. Se una vista viene male, riprova con Robusta."
                 : "Robusta: codice binario con fotogrammi complementari e attesa fissa, come nelle versioni precedenti.")
                .font(.caption2).foregroundStyle(Theme.textSecondary)
        }
        .onAppear {
            let url = CarSurface.modelURL
            DispatchQueue.global(qos: .utility).async { _ = CarSurface.shared.grid(url) }   // pronta per l'allineamento
        }
        .onChange(of: engine.views.count) { _ in viewName = nextSuggestion; position = .unknown }
    }

    private var coverageCard: some View {
        Card(title: "Copertura", systemImage: "chart.bar.xaxis") {
            let found = Set(engine.reconstructed.map { $0.key })
            ForEach(hub.codebook.entries, id: \.controller) { e in
                let n = found.filter { $0.controller == e.controller }.count
                HStack {
                    RoundedRectangle(cornerRadius: 2).fill(ControllerPalette.color(hub.config(e.controller)?.tint ?? 0)).frame(width: 4, height: 18)
                    Text(hub.name(of: e.controller)).font(.subheadline)
                    Spacer()
                    Text("\(n)/\(e.count)").font(Theme.mono)
                }
                ProgressView(value: Double(n), total: Double(max(e.count, 1))).tint(ControllerPalette.color(hub.config(e.controller)?.tint ?? 0))
            }
            let lowConf = engine.reconstructed.filter { $0.confidence < 0.5 }.count
            Text("\(engine.reconstructed.count) LED fisici · \(lowConf) con affidabilità bassa (visti da una sola vista o dispersi). Aggiungi viste dalle zone mancanti per completare.")
                .font(.caption2).foregroundStyle(Theme.textSecondary)
            HStack(spacing: 10) {
                Button { mapName = "Audi A1 · \(Date().formatted(date: .abbreviated, time: .shortened))"; showSave = true } label: {
                    Label("Salva mappa", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(AccentButtonStyle())
                .enabled(!engine.reconstructed.isEmpty && !engine.phase.isBusy && !saving)
                if let active = carMaps.active, active.isMeasured, engine.views.isEmpty {
                    Button("Continua mappa") { engine.resume(from: active) }
                        .buttonStyle(AccentButtonStyle(filled: false))
                }
            }
            Picker("Mappa di riferimento", selection: $referenceID) {
                Text("Nessuna (appoggio per forma)").tag(UUID?.none)
                ForEach(carMaps.maps.filter { $0.isMeasured }) { m in Text(m.name).tag(UUID?.some(m.id)) }
            }
            .onChange(of: referenceID) { id in engine.reference = carMaps.maps.first { $0.id == id }.map { MultiViewMapper.reference(from: $0) } }
            .pickerStyle(.menu)
            Text(referenceID == nil
                 ? "Con una mappa già giusta delle stesse centraline (es. quella sistemata) la nuova si appoggia confrontando i numeri dei LED: nessun lato scambiato, nessuno scivolamento."
                 : "La nuova mappa si appoggia su questa usando i LED con lo stesso numero, poi si rifinisce sulla carrozzeria. La mappa di riferimento non viene modificata.")
                .font(.caption2).foregroundStyle(Theme.textSecondary)
            if saving {
                HStack { ProgressView(); Text("Aggancio le viste e appoggio i LED sulla carrozzeria…").font(.caption) }
            }
            if let saved { Label("Salvata: \(saved)", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(Theme.ok) }
        }
    }

    private var viewsCard: some View {
        Card(title: "Viste", systemImage: "square.stack.3d.down.right") {
            if engine.views.isEmpty { Text("Nessuna vista ancora.").font(.caption).foregroundStyle(Theme.textSecondary) }
            ForEach(engine.views) { v in
                HStack(alignment: .top) {
                    Image(systemName: v.accepted ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(v.accepted ? Theme.ok : Theme.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(v.name).font(.subheadline)
                        Text("\(v.detections) punti · \(v.decoded) identificati · \(v.depthPoints) con profondità · mosso \(Int(v.movedCm)) cm")
                            .font(.caption2).foregroundStyle(Theme.textSecondary)
                        if !v.note.isEmpty {
                            Text(v.note).font(.caption2)
                                .foregroundStyle(v.note.hasPrefix("Non agganciata") || !v.accepted ? Theme.warning : Theme.ok)
                        }
                    }
                    Spacer()
                    Button { engine.removeView(v.id) } label: { Image(systemName: "trash") }.foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private var tipsCard: some View {
        Card(title: "Come scansionare", systemImage: "info.circle") {
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Collega tutte le centraline e lascia l'auto ferma, al buio o in penombra.")
                Text("2. Per ogni vista appoggia il telefono: serve fermo per circa un minuto. Se si muove più di 5 cm la vista viene scartata.")
                Text("3. Gira intorno all'auto seguendo le viste suggerite: ogni LED dovrebbe essere visto almeno da due viste.")
                Text("4. Con LiDAR basta anche una vista per LED; senza LiDAR la posizione 3D si ottiene incrociando due o più viste.")
                Text("5. I LED in parallelo (a Y) compaiono come due posizioni dello stesso pixel: avranno sempre lo stesso colore.")
            }
            .font(.caption)
        }
    }

    private func saveMap() {
        saving = true
        let ref = referenceID.flatMap { id in carMaps.maps.first { $0.id == id } }
        engine.makeMapAsync(name: mapName.isEmpty ? "Audi A1" : mapName, reference: ref) { map in
            carMaps.save(map)
            saved = map.name
            saving = false
        }
    }
}


/// Pianta dall'alto: l'auto al centro (muso in alto), le 8 posizioni attorno e "dall'alto".
/// Verde = già fatta, rossa = consigliata, il numero = LED ancora da vedere da lì. Tocca per sceglierla.
struct ScanGuideView: View {
    let suggestions: [ScanGuide.Suggestion]
    let next: ScanGuide.Suggestion?
    let done: Set<ViewPosition>
    @Binding var selected: ViewPosition

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let c = CGPoint(x: w / 2, y: h / 2)
            ZStack {
                // Auto vista dall'alto, muso in alto.
                RoundedRectangle(cornerRadius: 14).fill(Theme.surfaceHigh)
                    .frame(width: w * 0.22, height: h * 0.62).position(c)
                RoundedRectangle(cornerRadius: 6).stroke(Theme.stroke, lineWidth: 1)
                    .frame(width: w * 0.16, height: h * 0.22).position(x: c.x, y: c.y - h * 0.02)
                Text("MUSO").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                    .position(x: c.x, y: c.y - h * 0.27)
                ForEach(ScanGuide.candidates.filter { $0 != .top }, id: \.self) { pos in
                    let b = pos.bearing ?? 0
                    // bearing 0 = davanti (su), +90° = destra (a destra sullo schermo).
                    let p = CGPoint(x: c.x + sin(b) * w * 0.36, y: c.y - cos(b) * h * 0.42)
                    dot(pos).position(p)
                }
                dot(.top).position(x: w - 34, y: 22)
            }
        }
        .frame(height: 210)
    }

    private func dot(_ pos: ViewPosition) -> some View {
        let n = suggestions.first { $0.position == pos }?.toSee ?? 0
        let isDone = done.contains(pos), isNext = next?.position == pos, isSel = selected == pos
        let fill: Color = isDone ? Color(red: 0.2, green: 0.72, blue: 0.45) : (isNext ? Theme.accent : Theme.surfaceHigh)
        return Button { selected = pos } label: {
            VStack(spacing: 1) {
                Image(systemName: pos == .top ? "arrow.down.to.line" : (isDone ? "checkmark" : "camera.fill")).font(.system(size: 11, weight: .bold))
                Text(isDone ? "fatta" : "\(n)").font(.system(size: 9, weight: .semibold, design: .monospaced))
            }
            .foregroundColor(isDone || isNext ? .white : Theme.textSecondary)
            .frame(width: 44, height: 44)
            .background(Circle().fill(fill))
            .overlay(Circle().stroke(isSel ? Color.white : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pos.label)
    }
}

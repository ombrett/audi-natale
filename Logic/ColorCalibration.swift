import Foundation

/// Calibrazione colore di UNA centralina: ordine dei canali, guadagno per canale e correzioni anti-sfarfallio.
/// Si applica solo all'invio verso quella centralina (anteprima ed effetti restano gli stessi),
/// così due centraline con strisce o alimentazioni diverse mostrano lo stesso colore senza sfarfallare.
/// I campi aggiunti dopo sono opzionali: le calibrazioni già salvate restano leggibili.
struct ColorCalibration: Codable, Equatable {
    /// Quale colore logico va in ciascuno dei tre canali inviati alla centralina.
    enum ChannelOrder: String, Codable, CaseIterable, Identifiable {
        case rgb, rbg, grb, gbr, brg, bgr
        var id: String { rawValue }
        var label: String { rawValue.uppercased() }
    }

    var order: ChannelOrder = .rgb
    /// Guadagni 0…1 per rosso, verde, blu (bilanciamento e tetto per canale).
    var red = 1.0
    var green = 1.0
    var blue = 1.0
    /// Luminosità fatta dall'app (colori scalati) invece che dalla centralina, che riceve sempre 100%.
    var dimInApp: Bool? = nil
    /// Tetto di potenza 0.3…1: r+g+b di ogni LED non supera questa quota di 3×255 (alimentazione debole).
    var powerLimit: Double? = nil
    /// Valore minimo per canale (0…60): sotto la metà si spegne, sopra si porta al minimo (PWM instabile ai valori bassi).
    var minLevel: Int? = nil

    var dimsInApp: Bool { dimInApp == true }
    var power: Double { min(max(powerLimit ?? 1, 0.3), 1) }
    var floor: Int { min(max(minLevel ?? 0, 0), 60) }

    var isIdentity: Bool { order == .rgb && red == 1 && green == 1 && blue == 1 && !dimsInApp && power >= 1 && floor == 0 }

    /// Correzione consigliata per lo sfarfallio: luminosità dall'app, rosso all'85%, potenza all'80%, minimo 8.
    static func antiFlicker(keeping base: ColorCalibration) -> ColorCalibration {
        var c = base
        c.dimInApp = true
        c.red = min(c.red, 0.85)
        c.powerLimit = min(c.powerLimit ?? 1, 0.8)
        c.minLevel = max(c.minLevel ?? 0, 8)
        return c
    }

    /// Solo ordine e guadagni (senza luminosità, tetto e minimo).
    func apply(_ c: RGB) -> RGB { prepare(c, brightness: 100).color }

    /// Colore da inviare con la luminosità `brightness` (0…100) e la luminosità da mandare alla centralina.
    func prepare(_ c: RGB, brightness: Int) -> (color: RGB, brightness: Int) {
        var v = [Double(c.r) * clamp(red), Double(c.g) * clamp(green), Double(c.b) * clamp(blue)]
        if dimsInApp { let k = Double(min(max(brightness, 0), 100)) / 100; v = v.map { $0 * k } }
        let sum = v.reduce(0, +), cap = power * 765
        if sum > cap, sum > 0 { v = v.map { $0 * cap / sum } }
        if floor > 0 {
            let f = Double(floor)
            v = v.map { $0 <= 0 ? 0 : ($0 < f / 2 ? 0 : max($0, f)) }
        }
        let q = v.map { UInt8(min(255, max(0, $0.rounded()))) }
        let r = q[0], g = q[1], b = q[2]
        let out: RGB
        switch order {
        case .rgb: out = RGB(r: r, g: g, b: b)
        case .rbg: out = RGB(r: r, g: b, b: g)
        case .grb: out = RGB(r: g, g: r, b: b)
        case .gbr: out = RGB(r: g, g: b, b: r)
        case .brg: out = RGB(r: b, g: r, b: g)
        case .bgr: out = RGB(r: b, g: g, b: r)
        }
        return (out, dimsInApp ? 100 : brightness)
    }

    private func clamp(_ g: Double) -> Double { min(max(g, 0), 1) }
}

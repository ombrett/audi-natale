import Foundation

/// Calibrazione colore di UNA centralina: ordine dei canali e guadagno per canale.
/// Si applica solo all'invio verso quella centralina (anteprima ed effetti restano gli stessi),
/// così due centraline con strisce diverse mostrano lo stesso colore.
struct ColorCalibration: Codable, Equatable {
    /// Quale colore logico va in ciascuno dei tre canali inviati alla centralina.
    enum ChannelOrder: String, Codable, CaseIterable, Identifiable {
        case rgb, rbg, grb, gbr, brg, bgr
        var id: String { rawValue }
        var label: String { rawValue.uppercased() }
    }

    var order: ChannelOrder = .rgb
    /// Guadagni 0…1 per rosso, verde, blu (bilanciamento del bianco).
    var red = 1.0
    var green = 1.0
    var blue = 1.0

    /// Luminosità fatta dall'app (colori scalati) invece che dalla centralina, che riceve sempre 100%.
    /// Opzionale per restare compatibile con le calibrazioni già salvate.
    var dimInApp: Bool? = nil

    var dimsInApp: Bool { dimInApp == true }
    var isIdentity: Bool { order == .rgb && red == 1 && green == 1 && blue == 1 && !dimsInApp }

    /// Colore da inviare con la luminosità `brightness` (0…100) e la luminosità da mandare alla centralina.
    func prepare(_ c: RGB, brightness: Int) -> (color: RGB, brightness: Int) {
        let base = apply(c)
        guard dimsInApp else { return (base, brightness) }
        let k = Double(min(max(brightness, 0), 100)) / 100
        func s(_ v: UInt8) -> UInt8 { UInt8((Double(v) * k).rounded()) }
        return (RGB(r: s(base.r), g: s(base.g), b: s(base.b)), 100)
    }

    func apply(_ c: RGB) -> RGB {
        func s(_ v: UInt8, _ g: Double) -> UInt8 { UInt8(min(255, max(0, (Double(v) * min(max(g, 0), 1)).rounded()))) }
        let r = s(c.r, red), g = s(c.g, green), b = s(c.b, blue)
        switch order {
        case .rgb: return RGB(r: r, g: g, b: b)
        case .rbg: return RGB(r: r, g: b, b: g)
        case .grb: return RGB(r: g, g: r, b: b)
        case .gbr: return RGB(r: g, g: b, b: r)
        case .brg: return RGB(r: b, g: r, b: g)
        case .bgr: return RGB(r: b, g: g, b: r)
        }
    }
}

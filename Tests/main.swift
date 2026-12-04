import Foundation
import simd

// Test della logica di protocollo, eseguiti su macOS in GitHub Actions:
//   swiftc -O -o logictests Logic/*.swift Tests/main.swift && ./logictests
// I testi cifrati attesi provengono da catture pubblicate dell'app vendor:
//   8none1/idealLED att_protocol.md, KyleJamesWalker/glowmote docs/protocols/ideal-led.md

var failures = 0
var passed = 0

func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if condition {
        passed += 1
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name) \(detail())")
    }
}

func hex(_ s: String) -> [UInt8] {
    switch Hex.parse(s) {
    case .success(let b): return b
    case .failure(let e): fatalError("hex non valido nel test: \(e)")
    }
}

// MARK: Hex
check(Hex.parse("0d 44 4F") == .success([0x0D, 0x44, 0x4F]), "hex con spazi")
check(Hex.parse("0x0d,0x44") == .success([0x0D, 0x44]), "hex con 0x e virgole")
check(Hex.parse("0D:44") == .success([0x0D, 0x44]), "hex con due punti")
check(Hex.parse("abc") == .failure(.oddLength(3)), "hex lunghezza dispari")
check(Hex.parse("zz") == .failure(.invalidCharacter("z")), "hex carattere non valido")
check(Hex.parse("  ") == .failure(.empty), "hex vuoto")
check(Hex.string([0x0A, 0xFF]) == "0A FF", "hex to string")

// MARK: AES — vettori da catture pubblicate
let vectors: [(String, [UInt8], String)] = [
    ("TURN 00 (off)", IdealProtocol.power(false), "79d1dba40919c246a8580ae7d11b7884"),
    ("TURN 01 (on)", IdealProtocol.power(true), "84dd5042374150897ac82f39110968a8"),
    ("VE 00", IdealProtocol.versionQuery(second: false), "263a91cc5f1bf003ce437b733478ada2"),
    ("VE 01", IdealProtocol.versionQuery(second: true), "d12e61ad95a00bd3c56bee6f9cb545fe"),
    ("DEN 00", IdealProtocol.diyEnter(), "cbe9305dbde55cf3f8f13873f0920f2f"),
    ("DSTOP 01", IdealProtocol.diyExit(keepDrawing: true), "5eb9c3c21f0457240f0c39e0d0953039"),
    ("DSTOP 00", IdealProtocol.diyExit(keepDrawing: false), "5724de0f03efb16acbe078544cbc4ce1"),
    ("DOOD pixel 0 a51515 b65", try! IdealProtocol.diyPixel(index: 0, color: RGB(r: 0xA5, g: 0x15, b: 0x15), brightness: 65), "89875e93862614aca7f70d38702bff7b"),
    ("DOOD pixel 179 a50000 b50", try! IdealProtocol.diyPixel(index: 179, color: RGB(r: 0xA5, g: 0, b: 0), brightness: 50), "746a837fe5d1e12408d9e11f34df95a2"),
    ("DOOD fill 180 56a542 b50", try! IdealProtocol.diyFill(ledCount: 180, color: RGB(r: 0x56, g: 0xA5, b: 0x42), brightness: 50), "dcdd7fe7cbf6235242153c019b839bb9"),
]
for (name, plain, expected) in vectors {
    let cipher = IdealCrypto.encrypt(plain) ?? []
    check(Hex.string(cipher, separator: "").lowercased() == expected, "AES \(name)", "ottenuto \(Hex.string(cipher, separator: ""))")
    check(IdealCrypto.decrypt(hex(expected)) == plain, "AES decrypt \(name)")
}

// Colore rosso dalla cattura 8none1 (SGLS): decifra e verifica l'intestazione.
let sglsRed = IdealCrypto.decrypt(hex("2dec317e7181ccb079fc665ae43fa9dd")) ?? []
check(sglsRed == hex("0F 53 47 4C 53 00 00 64 50 1F 00 00 1F 00 00 32"), "decrypt SGLS rosso 8none1")

// MARK: Packet layout
check(IdealProtocol.diyExit(keepDrawing: true)[0] == 5, "DSTOP lunghezza 5")
check(try! IdealProtocol.diyPixel(index: 0, color: .red, brightness: 100) == hex("0d 44 4f 4f 44 01 00 00 02 64 ff 00 00 64 00 00"), "DOOD pixel 0 rosso")
check(try! IdealProtocol.diyPixel(index: 0, color: .blue, brightness: 100) == hex("0d 44 4f 4f 44 01 00 00 02 64 00 00 ff 64 00 00"), "DOOD pixel 0 blu")
check(try! IdealProtocol.diyPixel(index: 300, color: .red, brightness: 50)[6...7] == [0x01, 0x2C], "DOOD indice big-endian")
check((try? IdealProtocol.diyPixel(index: 400, color: .red, brightness: 50)) == nil, "DOOD indice 400 rifiutato")
check((try? IdealProtocol.diyPixel(index: 1599, color: .red, brightness: 50)) == nil, "DOOD indice 1599 rifiutato")
check((try? IdealProtocol.diyPixel(index: 0, color: .red, brightness: 101)) == nil, "DOOD luminosità 101 rifiutata")
check((try? IdealProtocol.diyFill(ledCount: 401, color: .red, brightness: 50)) == nil, "DOOD fill 401 rifiutato")

// MARK: Decodifica risposte
func plainReply(_ s: String) -> [UInt8] {
    var p = Array(s.utf8)
    p.insert(UInt8(p.count), at: 0)
    while p.count < 16 { p.append(0) }
    return p
}
check(IdealReplyDecoder.classify(plainReply("TURNOK")) == .ack(tag: "TURN"), "ack TURNOK")
check(IdealReplyDecoder.classify(hex("06 54 55 52 4E 4F 4B 00 06 53 47 4C 53 4F 4B 00")) == .ack(tag: "TURN"), "ack TURNOK con coda della tabella")
check(IdealReplyDecoder.classify(plainReply("DOODOK")) == .ack(tag: "DOOD"), "ack DOODOK")
check(IdealReplyDecoder.classify(plainReply("V024.11.03.7")) == .version("V024.11.03.7"), "versione")
var dootre = plainReply("DOOTREOK"); dootre[0] = 9; dootre[9] = 2
check(IdealReplyDecoder.classify(dootre) == .frameAck(tag: "DOOT", frame: 2), "ack frame DOOTREOK 2")
check(IdealReplyDecoder.classify([UInt8](repeating: 0xEE, count: 16)) == .unrecognized, "risposta non riconosciuta")
let encAck = IdealCrypto.encrypt(plainReply("DOODOK"))!
check(IdealReplyDecoder.decode(encAck)?.kind == .ack(tag: "DOOD"), "decode notifica cifrata")

// MARK: Tag
check(DecodedPlaintext(plain: hex("06 44 4F 4F 54 43 50 00 00 00 00 00 00 00 00 00")).tag == "DOOTCP", "tag più lungo DOOTCP")
check(DecodedPlaintext(plain: IdealProtocol.diyEnter()).tag == "DEN", "tag DEN")

// MARK: Sicurezza
func level(_ b: [UInt8], _ role: CharacteristicRole, _ enc: PayloadEncoding = .plaintextEncryptInApp, leds: Int = 400) -> SafetyLevel {
    CommandSafety.evaluate(bytes: b, role: role, encoding: enc, ledCount: leds).level
}
check(level(IdealProtocol.power(true), .command) == .documented, "TURN documentato")
check(level(hex("84dd5042374150897ac82f39110968a8"), .command, .alreadyEncrypted) == .documented, "TURN già cifrato documentato")
check(level(try! IdealProtocol.diyPixel(index: 0, color: .red, brightness: 50), .command) == .documented, "DOOD pixel 0 documentato")
check(level(try! IdealProtocol.diyPixel(index: 10, color: .red, brightness: 50), .command, leds: 5) == .blocked, "DOOD oltre numero LED bloccato")
check(level(hex("0d 44 4f 4f 44 01 06 40 02 64 ff 00 00 64 00 00"), .command) == .blocked, "DOOD indice 1600 bloccato")
check(level(hex("0d 44 4f 4f 44 01 00 00 02 00 ff 00 00 64 00 00"), .command) == .blocked, "DOOD velocità 0 bloccata")
check(level(hex("0d 44 4f 4f 44 01 00 00 01 64 ff 00 00 64 00 00"), .command) == .experimental, "DOOD modalità 1 sperimentale")
check(level(hex("09 4C 41 4D 50 4E 06 40 06 40 00 00 00 00 00 00"), .command) == .blocked, "LAMPN bloccato")
check(level(hex("05 54 45 53 54 00 00 00 00 00 00 00 00 00 00 00"), .command) == .blocked, "TEST bloccato")
check(level(hex("0e 43 54 01 01 00 00 64 00 64 00 00 00 00 00 00"), .command) == .blocked, "CT bloccato")
check(level(hex("05 41 42 43 44 00 00 00 00 00 00 00 00 00 00 00"), .command) == .blocked, "tag sconosciuto bloccato")
check(level(hex("0F 53 47 4C 53 0A 00 64 50 1F 00 00 1F 00 00 32"), .command) == .blocked, "SGLS modalità 10 bloccata")
check(level(hex("0F 53 47 4C 53 00 00 64 50 1F 00 00 1F 00 00 32"), .command) == .documented, "SGLS modalità 0 documentata")
check(level(hex("04 4D 4F 56 45 00 00 00 00 00 00 00 00 00 00 00"), .command) == .experimental, "MOVE sperimentale")
check(level(Array(IdealProtocol.power(true).dropLast()), .command) == .blocked, "comando da 15 byte bloccato")
check(level(IdealProtocol.power(true), .otaWrite) == .blocked, "AE01 bloccata")
check(level(IdealProtocol.power(true), .unknownWrite) == .blocked, "FD01 bloccata")
check(level(IdealProtocol.power(true), .unknownWriteNotify) == .blocked, "FD02 bloccata")
check(level(hex("02 00 32 00 00 00 00 00 00 00 00 00 00 00 00 00"), .rhythm) == .experimental, "960B livello sperimentale")
check(level(hex("02 0A 32 00 00 00 00 00 00 00 00 00 00 00 00 00"), .rhythm) == .blocked, "960B effetto 10 bloccato")
check(level([0x07, 0x00, 0xFF], .bulk) == .experimental, "bulk sperimentale")
check(level([UInt8](repeating: 0, count: 101), .bulk) == .blocked, "bulk 101 byte bloccato")

// MARK: Pianificatore pixel
let black200 = [RGB](repeating: .black, count: 200)
var oneRed = black200; oneRed[0] = .red
check(PixelPlanner.plan(current: black200, target: oneRed) == [.pixel(0, .red)], "plan: un pixel cambiato")
check(PixelPlanner.plan(current: oneRed, target: oneRed).isEmpty, "plan: nessun cambiamento")
check(PixelPlanner.plan(current: nil, target: oneRed) == [.fill(.black), .pixel(0, .red)], "plan: stato sconosciuto riempie")
var mostlyBlue = [RGB](repeating: .blue, count: 200); mostlyBlue[5] = .red
check(PixelPlanner.plan(current: black200, target: mostlyBlue) == [.fill(.blue), .pixel(5, .red)], "plan: riempi + eccezioni")
var state = black200
for op in PixelPlanner.plan(current: black200, target: mostlyBlue) { PixelPlanner.apply(op, to: &state) }
check(state == mostlyBlue, "plan: applicato produce il target")
var alt = black200
for i in stride(from: 0, to: 200, by: 2) { alt[i] = .red }
let altPlan = PixelPlanner.plan(current: black200, target: alt)
check(altPlan.count == 100, "plan: alternato 100 operazioni", "\(altPlan.count)")
var s2 = black200
for op in altPlan { PixelPlanner.apply(op, to: &s2) }
check(s2 == alt, "plan: alternato corretto")
check(PixelPlanner.mostFrequent([.red, .blue, .blue]) == .blue, "colore più frequente")

// MARK: Effetti (vettori glowmote, catture su ISP-50542B)
func cipherHex(_ p: [UInt8]) -> String { Hex.string(IdealCrypto.encrypt(p) ?? [], separator: "").lowercased() }
let sglsRedEffect = try! IdealProtocol.effect(mode: 0, reversed: false, speed: 0x50, foreground: .red, background: .red, brightness: 100)
check(cipherHex(sglsRedEffect) == "73baa3e311ef375b0c2965911e7f5357", "SGLS rosso = cattura")
let sglsGreen = try! IdealProtocol.effect(mode: 0, reversed: false, speed: 0x50, foreground: .green, background: .green, brightness: 100)
check(cipherHex(sglsGreen) == "a06566adefd31c59d5c85979620ce9ef", "SGLS verde = cattura")
let sglsBlue = try! IdealProtocol.effect(mode: 0, reversed: false, speed: 0x50, foreground: .blue, background: .blue, brightness: 100)
check(cipherHex(sglsBlue) == "c7f95a08c3583941208cca2d3e6e91c0", "SGLS blu = cattura")
check((try? IdealProtocol.effect(mode: 10, reversed: false, speed: 50, foreground: .red, background: .blue, brightness: 50)) == nil, "SGLS modalità 10 rifiutata")
check(IdealEffects.scale(.red, 0) == RGB(r: 2, g: 0, b: 0), "scala: canale acceso minimo 2")
let magenta = RGB(r: 0xFF, g: 0, b: 0xFF), violet = RGB(r: 0x14, g: 0, b: 0xCB)
let sc1 = try! IdealProtocol.scene(effect: 7, reversed: false, speed: 5, colors: [magenta, violet], brightness: 0x1D)
check(cipherHex(sc1.header) == "612074c06b15b5b0616f2569e669062c", "MULT velocità 5 luminosità 29 = cattura")
check(Array(sc1.frame.prefix(8)) == hex("07 00 49 00 49 05 00 3a") && sc1.frame.count == 20, "MULT frame colori = cattura, 20 byte")
let sc2 = try! IdealProtocol.scene(effect: 7, reversed: false, speed: 100, colors: [magenta, violet], brightness: 100)
check(cipherHex(sc2.header) == "29d3a784888e6dcd9baaccee9809a18c", "MULT velocità 100 = cattura")
let sc3 = try! IdealProtocol.scene(effect: 7, reversed: true, speed: 100, colors: [magenta, violet], brightness: 100)
check(cipherHex(sc3.header) == "c8d3bced6b94ddee42f40213ea1866ce", "MULT invertito = cattura")
check((try? IdealProtocol.scene(effect: 0, reversed: false, speed: 50, colors: Array(repeating: .red, count: 7), brightness: 50)) == nil, "MULT 7 colori rifiutato (MTU 23)")
check((try? IdealProtocol.scene(effect: 12, reversed: false, speed: 50, colors: [.red], brightness: 50)) == nil, "MULT effetto 12 rifiutato")
check(level(sc1.header, .command) == .experimental, "MULT sperimentale")
check(level(try! IdealProtocol.effect(mode: 3, reversed: false, speed: 50, foreground: .red, background: .blue, brightness: 50), .command) == .experimental, "SGLS modalità 3 sperimentale")
check(try! IdealProtocol.diyPixel(index: 5, color: .red, brightness: 50, mode: 1, speed: 30)[8...9] == [0x01, 0x1E], "DOOD respiro velocità 30")
check((try? IdealProtocol.diyPixel(index: 5, color: .red, brightness: 50, mode: 0, speed: 0)) == nil, "DOOD velocità 0 rifiutata")

// MARK: Editor su mappa
let mp: [MappedPoint] = [
    MappedPoint(index: 0, x: 0.1, y: 0.5, confidence: 1, area: 4),
    MappedPoint(index: 1, x: 0.5, y: 0.5, confidence: 1, area: 4),
    MappedPoint(index: 1, x: 0.9, y: 0.9, confidence: 1, area: 4),   // seconda fila (Y)
    MappedPoint(index: nil, x: 0.3, y: 0.3, confidence: 0, area: 4),
]
check(MapPainter.nearestIndex(points: mp, x: 52, y: 50, width: 100, height: 100, maxDistance: 10) == 1, "mappa: punto più vicino")
check(MapPainter.nearestIndex(points: mp, x: 30, y: 30, width: 100, height: 100, maxDistance: 10) == nil, "mappa: punto senza indice ignorato")
let masked = MapPainter.apply(points: mp, to: [RGB](repeating: .black, count: 3), color: .red, background: .blue) { x, _ in x > 0.8 }
check(masked == [.blue, .red, .black], "mappa: maschera testo, Y basta una copia, non mappati intatti")
check(MapPainter.previewLevel(mode: .flash, speed: 50, time: 0) == 1, "anteprima lampeggio acceso")
check(MapPainter.previewLevel(mode: .static, speed: 50, time: 1.23) == 1, "anteprima fisso")
check(MapPainter.previewPeriod(speed: 100) < MapPainter.previewPeriod(speed: 1), "anteprima: 100 più veloce")

// MARK: Mappatura — codifica
let plan200 = MappingPlan(ledCount: 200)
check(plan200.bits == 8, "mappatura: 8 bit per 200 LED", "\(plan200.bits)")
check(plan200.frames.count == 18, "mappatura: 18 fotogrammi per 200 LED")
check(MappingPlan(ledCount: 400).bits == 9, "mappatura: 9 bit per 400 LED")
check(MappingPlan(ledCount: 255).bits == 8 && MappingPlan(ledCount: 256).bits == 9, "mappatura: confine 255/256")
var allCodesUnique = Set<Int>()
for i in 0..<200 { allCodesUnique.insert(MappingPlan.code(forIndex: i)) }
check(allCodesUnique.count == 200 && !allCodesUnique.contains(0), "mappatura: codici unici, mai 0")
check(plan200.pattern(for: .allOn, on: .green).allSatisfy { $0 == .green }, "mappatura: tutto acceso")
for i in [0, 1, 99, 199] {
    let pairs: [(Float, Float)] = (0..<plan200.bits).map { b in
        plan200.isOn(index: i, in: .bit(b, inverted: false)) ? (200, 10) : (10, 200)
    }
    check(plan200.decode(pairs).index == i, "mappatura: decodifica indice \(i)")
}
check(plan200.decode([(100, 98)] + Array(repeating: (200, 10), count: 7)).index == nil, "mappatura: bit indeciso scartato")
check(plan200.decode(Array(repeating: (200, 10), count: 8)).index == nil, "mappatura: codice 255 fuori range scartato")

// MARK: Mappatura — immagini sintetiche (2 file a Y: ogni indice in due posizioni)
struct LCG { var s: UInt64; mutating func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float(s >> 40) / Float(1 << 24) } }
let W = 260, H = 60
var ledPositions: [(Int, Double, Double)] = []
for i in 0..<40 {
    ledPositions.append((i, 5 + Double(i) * 6.2, 15))   // fila 1
    ledPositions.append((i, 5 + Double(i) * 6.2, 45))   // fila 2, stesso indice
}
let plan40 = MappingPlan(ledCount: 40)
var rng = LCG(s: 42)
func render(_ frame: MappingPlan.Frame) -> GrayImage {
    var img = GrayImage(width: W, height: H)
    for y in 0..<H { for x in 0..<W { img[x, y] = 20 + Float(x) * 0.1 + rng.next() * 6 } }   // ambiente + rumore
    // riflesso fisso sul pavimento, presente in tutti i fotogrammi
    for y in 28...32 { for x in 100...140 { img[x, y] += 60 } }
    for (i, lx, ly) in ledPositions where plan40.isOn(index: i, in: frame) {
        for y in max(0, Int(ly) - 3)...min(H - 1, Int(ly) + 3) {
            for x in max(0, Int(lx) - 3)...min(W - 1, Int(lx) + 3) {
                let d2 = (Double(x) - lx) * (Double(x) - lx) + (Double(y) - ly) * (Double(y) - ly)
                img[x, y] = min(255, img[x, y] + Float(180 * exp(-d2 / 2.0)))
            }
        }
    }
    return img
}
var synthetic: [MappingPlan.Frame: GrayImage] = [:]
for f in plan40.frames { synthetic[f] = render(f) }
let mapped = MappingDecoder.decode(plan: plan40, frames: synthetic)
let summary = MappingDecoder.summarize(mapped, ledCount: 40)
check(mapped.count == 80, "mappatura sintetica: 80 punti trovati", "\(mapped.count)")
check(summary.decoded == 80, "mappatura sintetica: tutti decodificati", "\(summary.decoded)")
check(summary.missing.isEmpty, "mappatura sintetica: nessun indice mancante", "\(summary.missing)")
check(summary.duplicatedIndices == 40 && summary.conflicts == 0, "mappatura sintetica: ogni indice due volte (Y)")
var positionsOK = true
for p in mapped {
    guard let i = p.index else { positionsOK = false; continue }
    let expectedX = (5 + Double(i) * 6.2) / Double(W - 1)
    if abs(p.x - expectedX) > 0.01 { positionsOK = false }
}
check(positionsOK, "mappatura sintetica: posizioni coerenti con gli indici")
check(BlobDetector.detect(GrayImage(width: 10, height: 10, fill: 30)).isEmpty, "blob: immagine uniforme senza punti")

// LED fusi nell'immagine (2,5 px di distanza): la decodifica per pixel li separa
let plan8 = MappingPlan(ledCount: 8)
let merged: [(Int, Double, Double)] = [(3, 20, 10), (4, 22.5, 10), (6, 40, 10)]
func renderMerged(_ frame: MappingPlan.Frame) -> GrayImage {
    var img = GrayImage(width: 60, height: 20, fill: 25)
    for (i, lx, ly) in merged where plan8.isOn(index: i, in: frame) {
        for y in 0..<20 { for x in 0..<60 {
            let d2 = (Double(x) - lx) * (Double(x) - lx) + (Double(y) - ly) * (Double(y) - ly)
            img[x, y] = min(255, img[x, y] + Float(180 * exp(-d2 / 2.0)))
        } }
    }
    return img
}
var mergedFrames: [MappingPlan.Frame: GrayImage] = [:]
for f in plan8.frames { mergedFrames[f] = renderMerged(f) }
let mergedPts = MappingDecoder.decode(plan: plan8, frames: mergedFrames)
let mergedIdx = Set(mergedPts.compactMap { $0.index })
check(mergedIdx == [3, 4, 6], "mappatura: LED fusi separati per codice", "\(mergedPts.map { ($0.index ?? -1, Int($0.x * 59)) })")

// Riflesso debole di un LED: scartato se esistono già le copie attese
let plan4 = MappingPlan(ledCount: 4)
func renderReflect(_ frame: MappingPlan.Frame) -> GrayImage {
    var img = GrayImage(width: 60, height: 20, fill: 20)
    let spots: [(Double, Double, Float)] = [(10, 5, 180), (30, 5, 180), (50, 15, 25)]   // 2 copie + riflesso
    if plan4.isOn(index: 1, in: frame) {
        for (lx, ly, amp) in spots {
            for y in 0..<20 { for x in 0..<60 {
                let d2 = (Double(x) - lx) * (Double(x) - lx) + (Double(y) - ly) * (Double(y) - ly)
                img[x, y] += amp * Float(exp(-d2 / 2.0))
            } }
        }
    }
    return img
}
var reflFrames: [MappingPlan.Frame: GrayImage] = [:]
for f in plan4.frames { reflFrames[f] = renderReflect(f) }
let reflPts = MappingDecoder.decode(plan: plan4, frames: reflFrames).filter { $0.index == 1 }
check(reflPts.count == 2, "mappatura: riflesso debole scartato", "\(reflPts.count)")

// MARK: Codifica rapida (peso costante)
let sp800 = MappingPlan(ledCount: 800, coding: .sparse)
let words800 = (0..<800).map { sp800.codeword(forIndex: $0) }
check(Set(words800).count == 800 && words800.allSatisfy { $0.nonzeroBitCount == sp800.weight },
      "rapida: 800 parole distinte, tutte con \(sp800.weight) fotogrammi accesi", "\(sp800.bits) fotogrammi-codice")
check(sp800.frames.count < MappingPlan(ledCount: 800).frames.count && sp800.frames.first == .allOff,
      "rapida: meno fotogrammi della binaria", "\(sp800.frames.count) contro \(MappingPlan(ledCount: 800).frames.count)")
let perFrameOn = (0..<sp800.bits).map { j in (0..<200).filter { sp800.isOn(index: $0, in: .word(j)) }.count }
check(perFrameOn.max()! <= 200 * sp800.weight / sp800.bits + 25, "rapida: fotogrammi equilibrati (pochi LED accesi per volta)", "\(perFrameOn)")
check((0..<800).allSatisfy { sp800.index(forCodeword: sp800.codeword(forIndex: $0)) == $0 }, "rapida: parola → indice")
let tBin = MappingPlan(ledCount: 800).estimatedSeconds(settle: 0.75)
let tSpSame = sp800.estimatedSeconds(settle: 0.75)
let tSp = sp800.estimatedSeconds(settle: 0.4)
check(tSpSame < 0.7 * tBin && tSp < 0.45 * tBin, "rapida: tempo stimato per vista",
      String(format: "binaria %.0f s → rapida %.0f s (stessa attesa) / %.0f s (attesa adattiva)", tBin, tSpSame, tSp))
let sp400 = MappingPlan(ledCount: 400, coding: .sparse)
check(sp400.estimatedSeconds(settle: 0.4) < tSp, "rapida: metà auto ancora più veloce", String(format: "%d fotogrammi, %.0f s", sp400.frames.count, sp400.estimatedSeconds(settle: 0.4)))
check(Codebook(controllers: (0..<4).map { ControllerConfig(name: "P\($0)", bleName: "p\($0)", ledCount: 200, order: $0) }, coding: .sparse).plan == sp800, "rapida: codebook condiviso da 4 centraline")

let sp40 = MappingPlan(ledCount: 40, coding: .sparse)
func renderPlan(_ plan: MappingPlan, _ frame: MappingPlan.Frame) -> GrayImage {
    var img = GrayImage(width: W, height: H)
    for y in 0..<H { for x in 0..<W { img[x, y] = 20 + Float(x) * 0.1 + rng.next() * 6 } }
    for y in 28...32 { for x in 100...140 { img[x, y] += 60 } }
    for (i, lx, ly) in ledPositions where plan.isOn(index: i, in: frame) {
        for y in max(0, Int(ly) - 3)...min(H - 1, Int(ly) + 3) {
            for x in max(0, Int(lx) - 3)...min(W - 1, Int(lx) + 3) {
                let d2 = (Double(x) - lx) * (Double(x) - lx) + (Double(y) - ly) * (Double(y) - ly)
                img[x, y] = min(255, img[x, y] + Float(180 * exp(-d2 / 2.0)))
            }
        }
    }
    return img
}
var spFrames: [MappingPlan.Frame: GrayImage] = [:]
for f in sp40.frames { spFrames[f] = renderPlan(sp40, f) }
let spMapped = MappingDecoder.decode(plan: sp40, frames: spFrames)
let spSum = MappingDecoder.summarize(spMapped, ledCount: 40)
var spPosOK = true
for p in spMapped { if let i = p.index, abs(p.x - (5 + Double(i) * 6.2) / Double(W - 1)) > 0.01 { spPosOK = false } }
check(spMapped.count == 80 && spSum.decoded == 80 && spSum.missing.isEmpty && spSum.conflicts == 0 && spPosOK,
      "rapida: mappatura sintetica completa (80 punti, posizioni giuste)", "\(spMapped.count) punti, \(spSum.decoded) decodificati, \(sp40.frames.count) fotogrammi invece di \(plan40.frames.count)")
let spMerged8 = MappingPlan(ledCount: 8, coding: .sparse)
var spMergedFrames: [MappingPlan.Frame: GrayImage] = [:]
for f in spMerged8.frames {
    var img = GrayImage(width: 60, height: 20, fill: 25)
    for (i, lx, ly) in merged where spMerged8.isOn(index: i, in: f) {
        for y in 0..<20 { for x in 0..<60 {
            let d2 = (Double(x) - lx) * (Double(x) - lx) + (Double(y) - ly) * (Double(y) - ly)
            img[x, y] = min(255, img[x, y] + Float(180 * exp(-d2 / 2.0)))
        } }
    }
    spMergedFrames[f] = img
}
let spMergedIdx = Set(MappingDecoder.decode(plan: spMerged8, frames: spMergedFrames).compactMap { $0.index })
check(spMergedIdx == [3, 4, 6], "rapida: LED fusi separati per codice", "\(spMergedIdx.sorted())")
// Attesa adattiva: immagini uguali = ferme; spento contro acceso = cambiate.
let stillA = renderPlan(sp40, .word(0)), offImg = renderPlan(sp40, .allOff), other = renderPlan(sp40, .word(1))
check(GrayImage.relativeChange(stillA, stillA) < 0.01 && GrayImage.relativeChange(offImg, stillA) > 0.5 && GrayImage.relativeChange(stillA, other) > 0.15,
      "rapida: attesa adattiva riconosce immagine ferma e nuovo disegno",
      String(format: "uguali %.2f, spento→acceso %.2f, codice 1→2 %.2f", GrayImage.relativeChange(stillA, stillA), GrayImage.relativeChange(offImg, stillA), GrayImage.relativeChange(stillA, other)))

// MARK: Codifica a colori
let col800 = MappingPlan(ledCount: 800, coding: .color)
let colWords = (0..<800).map { col800.codeword(forIndex: $0) }
check(Set(colWords).count == 800 && (0..<800).allSatisfy { col800.index(forCodeword: colWords[$0]) == $0 }
      && colWords.allSatisfy { MappingPlan.litMask($0, colored: true).nonzeroBitCount == col800.weight },
      "colori: 800 parole distinte", "\(col800.weight) su \(col800.bits) fotogrammi, \(col800.frames.count) fotogrammi in tutto")
let tCol = col800.estimatedSeconds(settle: 0.4)
check(col800.frames.count < sp800.frames.count && tCol < 0.8 * tSp, "colori: più veloce della rapida",
      String(format: "%d fotogrammi, %.0f s contro %d e %.0f s (robusta %.0f s)", col800.frames.count, tCol, sp800.frames.count, tSp, tBin))
let colOn = (0..<col800.bits).map { j in (0..<200).filter { col800.isOn(index: $0, in: .word(j)) }.count }
check(colOn.max()! - colOn.min()! <= 6, "colori: fotogrammi equilibrati", "\(colOn)")
let colCB = Codebook(controllers: (0..<2).map { ControllerConfig(name: "P\($0)", bleName: "p\($0)", ledCount: 200, order: $0) }, coding: .color)
let colT = colCB.targets(for: .word(0), on: .green)
check(colT.values.allSatisfy { $0.allSatisfy { MappingPlan.symbolColors.contains($0) } } && colT.values.joined().contains(RGB(r: 0, g: 0, b: 255)),
      "colori: le centraline ricevono solo rosso, verde, blu o spento")
let col40 = MappingPlan(ledCount: 40, coding: .color)
func renderColor(_ plan: MappingPlan, _ frame: MappingPlan.Frame, leds: [(Int, Double, Double)], w: Int, h: Int) -> ColorImage {
    var r = [Float](repeating: 0, count: w * h), g = r, b = r
    for y in 0..<h { for x in 0..<w {
        let base = 20 + Float(x) * 0.1
        r[y * w + x] = base + rng.next() * 6; g[y * w + x] = base + rng.next() * 6; b[y * w + x] = base + 4 + rng.next() * 6
    } }
    if h > 32 && w > 140 { for y in 28...32 { for x in 100...140 { r[y * w + x] += 60; g[y * w + x] += 55; b[y * w + x] += 50 } } }
    for (i, lx, ly) in leds {
        let sym = plan.symbol(index: i, in: frame)
        guard sym != 0 else { continue }
        // Colori della camera non puri: un po' di diafonia tra i canali, blu più debole.
        let amp: (Float, Float, Float) = sym == 1 ? (200, 25, 15) : (sym == 2 ? (30, 190, 60) : (15, 50, 140))
        for y in max(0, Int(ly) - 3)...min(h - 1, Int(ly) + 3) {
            for x in max(0, Int(lx) - 3)...min(w - 1, Int(lx) + 3) {
                let d2 = (Double(x) - lx) * (Double(x) - lx) + (Double(y) - ly) * (Double(y) - ly)
                let e = Float(exp(-d2 / 2.0))
                r[y * w + x] = min(255, r[y * w + x] + amp.0 * e); g[y * w + x] = min(255, g[y * w + x] + amp.1 * e); b[y * w + x] = min(255, b[y * w + x] + amp.2 * e)
            }
        }
    }
    return ColorImage(width: w, height: h, r: r, g: g, b: b)
}
var colFrames: [MappingPlan.Frame: ColorImage] = [:]
var colGray: [MappingPlan.Frame: GrayImage] = [:]
for f in col40.frames { let c = renderColor(col40, f, leds: ledPositions, w: W, h: H); colFrames[f] = c; colGray[f] = c.gray }
let colMapped = MappingDecoder.decode(plan: col40, frames: colGray, colorFrames: colFrames)
let colSum = MappingDecoder.summarize(colMapped, ledCount: 40)
var colPosOK = true
for p in colMapped { if let i = p.index, abs(p.x - (5 + Double(i) * 6.2) / Double(W - 1)) > 0.01 { colPosOK = false } }
check(colMapped.count == 80 && colSum.decoded == 80 && colSum.missing.isEmpty && colSum.conflicts == 0 && colPosOK,
      "colori: mappatura sintetica completa (80 punti, posizioni giuste)", "\(colMapped.count) punti, \(colSum.decoded) decodificati, \(col40.frames.count) fotogrammi")
let colMergedPlan = MappingPlan(ledCount: 8, coding: .color)
var colMergedFrames: [MappingPlan.Frame: ColorImage] = [:]
for f in colMergedPlan.frames { colMergedFrames[f] = renderColor(colMergedPlan, f, leds: merged.map { ($0.0, $0.1, $0.2) }, w: 60, h: 20) }
let colMergedIdx = Set(MappingDecoder.decode(plan: colMergedPlan, frames: colMergedFrames.mapValues { $0.gray }, colorFrames: colMergedFrames).compactMap { $0.index })
check(colMergedIdx == [3, 4, 6], "colori: LED fusi separati per codice", "\(colMergedIdx.sorted())")

// MARK: Import di una mappa sistemata fuori dall'app
do {
    let data = try Data(contentsOf: URL(fileURLWithPath: "Tests/fixtures/mappa_importata.json"))
    let maps = try JSONDecoder().decode([CarMap].self, from: data)
    check(maps.count == 1 && maps[0].leds.count == 800, "import: mappa esportata e sistemata si legge", "\(maps.first?.leds.count ?? 0) LED")
} catch { check(false, "import: mappa esportata e sistemata si legge", "\(error)") }

// MARK: Calibrazione colore per centralina
do {
    var cal = ColorCalibration()
    check(cal.isIdentity && cal.apply(RGB(r: 200, g: 10, b: 30)) == RGB(r: 200, g: 10, b: 30), "calibrazione: neutra non cambia i colori")
    cal.order = .grb
    check(cal.apply(.red) == RGB(r: 0, g: 255, b: 0) && cal.apply(.green) == RGB(r: 255, g: 0, b: 0) && cal.apply(.blue) == .blue, "calibrazione: ordine GRB scambia rosso e verde")
    cal = ColorCalibration(order: .rgb, red: 0.8, green: 1, blue: 0.5)
    check(cal.apply(RGB(r: 255, g: 255, b: 255)) == RGB(r: 204, g: 255, b: 128), "calibrazione: guadagni per canale")
    let allOrders = ColorCalibration.ChannelOrder.allCases.map { o -> Set<RGB> in
        let c = ColorCalibration(order: o); return [c.apply(.red), c.apply(.green), c.apply(.blue)]
    }
    check(allOrders.allSatisfy { $0 == [RGB.red, .green, .blue] } && Set(ColorCalibration.ChannelOrder.allCases.map { ColorCalibration(order: $0).apply(RGB(r: 1, g: 2, b: 3)) }).count == 6,
          "calibrazione: 6 ordini diversi, tutti permutazioni")
    var dim = ColorCalibration(); dim.dimInApp = true
    let pr = dim.prepare(RGB(r: 255, g: 100, b: 0), brightness: 40)
    check(!dim.isIdentity && pr.brightness == 100 && pr.color == RGB(r: 102, g: 40, b: 0) && ColorCalibration().prepare(.red, brightness: 40).color == .red && ColorCalibration().prepare(.red, brightness: 40).brightness == 40,
          "calibrazione: luminosità fatta dall'app (centralina sempre al 100%)")
    var pw = ColorCalibration(); pw.powerLimit = 0.8
    check(pw.prepare(RGB(r: 255, g: 255, b: 255), brightness: 100).color == RGB(r: 204, g: 204, b: 204) && pw.apply(.red) == .red,
          "calibrazione: tetto di potenza abbassa il bianco ma non il rosso da solo")
    var fl = ColorCalibration(); fl.minLevel = 10
    check(fl.apply(RGB(r: 3, g: 6, b: 200)) == RGB(r: 0, g: 10, b: 200), "calibrazione: valore minimo (spegne sotto la metà, porta al minimo sopra)")
    let af = ColorCalibration.antiFlicker(keeping: ColorCalibration(order: .grb))
    check(af.order == .grb && af.dimsInApp && af.red == 0.85 && af.power == 0.8 && af.floor == 8, "calibrazione: correzione sfarfallio in un tocco")
    let oldCal = try? JSONDecoder().decode(ColorCalibration.self, from: Data(#"{"order":"grb","red":1,"green":0.9,"blue":1}"#.utf8))
    check(oldCal?.order == .grb && oldCal?.dimsInApp == false, "calibrazione: calibrazioni senza la nuova opzione si leggono")
    let old = #"{"id":"88C94CA4-53A9-4F7E-8DB8-70746D20CD31","name":"Centralina 1","bleName":"ISP-B0717F","ledCount":200,"order":0,"copiesPerPixel":2,"enabled":true,"tint":0}"#
    let dec = try? JSONDecoder().decode(ControllerConfig.self, from: Data(old.utf8))
    check(dec != nil && dec?.calibration == nil, "calibrazione: le centraline salvate prima si leggono ancora")
}

// MARK: Identità LED e multicentralina
let cA = ControllerConfig(name: "A", bleName: "ISP-A", ledCount: 200, order: 0)
let cB = ControllerConfig(name: "B", bleName: "ISP-B", ledCount: 400, order: 1)
let cC = ControllerConfig(name: "C", bleName: "ISP-C", ledCount: 500, order: 2)   // oltre 400: limitato
let cD = ControllerConfig(name: "D", bleName: "ISP-D", ledCount: 600, order: 3, enabled: false)
let book = Codebook(controllers: [cC, cA, cB, cD])
check(book.total == 200 + 400 + 400, "codebook: totale con limite 400 e centralina disattivata", "\(book.total)")
check(book.plan.bits == 10, "codebook: 10 bit per 1000 LED", "\(book.plan.bits)")
check(book.globalIndex(LEDKey(controller: cB.id, pixel: 0)) == 200, "codebook: offset seconda centralina")
check(book.globalIndex(LEDKey(controller: cA.id, pixel: 200)) == nil, "codebook: pixel fuori range")
var roundTrip = true
for g in stride(from: 0, to: book.total, by: 37) {
    guard let k = book.key(forGlobal: g), book.globalIndex(k) == g else { roundTrip = false; break }
}
check(roundTrip, "codebook: andata e ritorno indici globali")
let t1 = book.targets(for: .bit(0, inverted: false), on: .green)
check(t1[cA.id]?.count == 200 && t1[cB.id]?.count == 400 && t1[cD.id] == nil, "codebook: disegni per centralina")
check(book.plan.isOn(index: book.globalIndex(LEDKey(controller: cB.id, pixel: 5))!, in: .bit(0, inverted: false)) == (t1[cB.id]![5] == .green), "codebook: fotogramma coerente con i codici globali")
let split = FrameSplitter.split([LEDKey(controller: cA.id, pixel: 3): .red], controllers: [cA, cB])
check(split[cA.id]?[3] == .red && split[cA.id]?[4] == .black && split[cB.id]?.count == 400, "split: colori per centralina")
let book1600 = Codebook(controllers: (0..<4).map { ControllerConfig(name: "C\($0)", bleName: "ISP-\($0)", ledCount: 400, order: $0) })
check(book1600.total == 1600 && book1600.plan.bits == 11 && book1600.plan.frames.count == 24, "codebook: 4×400 = 1600 LED, 11 bit, 24 fotogrammi")

// MARK: Geometria 3D
let target3 = SIMD3<Double>(1.0, 0.5, -2.0)
let camA = SIMD3<Double>(0, 0, 0), camB = SIMD3<Double>(2, 0, 0), camC = SIMD3<Double>(0, 1.5, 1)
let rA = Ray(origin: camA, direction: target3 - camA), rB = Ray(origin: camB, direction: target3 - camB)
if let cp = Triangulation.closestPoint(rA, rB) {
    check(simd_distance(cp.point, target3) < 1e-6 && cp.gap < 1e-6, "triangolazione: due raggi")
} else { check(false, "triangolazione: due raggi") }
let ls = Triangulation.leastSquares([rA, rB, Ray(origin: camC, direction: target3 - camC)])
check(ls.map { simd_distance($0, target3) < 1e-6 } == true, "triangolazione: minimi quadrati")
check(Triangulation.closestPoint(rA, Ray(origin: camB, direction: rA.direction)) == nil, "triangolazione: raggi paralleli")
// Pixel a Y: due LED fisici, visti da 3 viste; più un punto da profondità
let keyY = LEDKey(controller: cA.id, pixel: 7)
let pL = SIMD3<Double>(1.5, 0.6, 0.85), pR = SIMD3<Double>(1.5, 0.6, -0.85)
let cams: [SIMD3<Double>] = [SIMD3(4, 1.2, 0), SIMD3(3, 1.2, 3), SIMD3(3, 1.2, -3)]
var obsY: [LEDObservation] = []
for (v, cam) in cams.enumerated() {
    obsY.append(LEDObservation(key: keyY, view: v, point: nil, ray: Ray(origin: cam, direction: pL - cam)))
    obsY.append(LEDObservation(key: keyY, view: v, point: nil, ray: Ray(origin: cam, direction: pR - cam)))
}
let recY = LEDReconstructor.reconstruct(obsY, maxCopies: 2)
check(recY.count == 2, "ricostruzione: due posizioni per un pixel a Y", "\(recY.count)")
check(recY.contains { simd_distance($0.position, pL) < 0.02 } && recY.contains { simd_distance($0.position, pR) < 0.02 }, "ricostruzione: posizioni corrette",
      "\(recY.map { $0.position })")
let recDepth = LEDReconstructor.reconstruct([LEDObservation(key: keyY, view: 0, point: pL, ray: nil)], maxCopies: 2)
check(recDepth.count == 1 && recDepth[0].views == 1, "ricostruzione: un punto di profondità basta")
let recOneRay = LEDReconstructor.reconstruct([LEDObservation(key: keyY, view: 0, point: nil, ray: rA)], maxCopies: 2)
check(recOneRay.isEmpty, "ricostruzione: un solo raggio non basta")
// Allineamento: nuvola lungo una direzione a 30° → asse x dell'auto
let ang = 30.0 * Double.pi / 180
let cloud = (0..<50).map { i -> SIMD3<Double> in
    let s = Double(i) / 49 * 4 - 2
    return SIMD3(5 + s * cos(ang), 1 + 0.1 * Double(i % 3), 2 + s * sin(ang))
}
let al = AutoAlign.fit(cloud)
let alongX = cloud.map { al.toCar($0) }
check(alongX.allSatisfy { abs($0.z) < 0.01 }, "allineamento: asse principale su x", "\(alongX.map { $0.z }.max() ?? 0)")
check(ZoneClassifier.zone(of: SIMD3(1.9, 0.6, 0)) == .front && ZoneClassifier.zone(of: SIMD3(-1.9, 0.6, 0)) == .rear
      && ZoneClassifier.zone(of: SIMD3(0, 0.6, -0.8)) == .left && ZoneClassifier.zone(of: SIMD3(0, 0.6, 0.8)) == .right
      && ZoneClassifier.zone(of: SIMD3(0, 1.3, 0)) == .roof, "zone dell'auto")

// MARK: Motore effetti
let ctrl = UUID()
var effPts: [EffectPoint] = (0..<40).map { EffectPoint(key: LEDKey(controller: ctrl, pixel: $0), position: SIMD3(-2 + Double($0) * 0.1, 0.5, -0.8)) }
effPts.append(EffectPoint(key: LEDKey(controller: ctrl, pixel: 20), position: SIMD3(1.9, 0.5, 0.8)))   // copia a Y del pixel 20 (frontale)
let ctx = EffectContext(points: effPts)
var solidP = EffectParams(); solidP.kind = .solid; solidP.colors = [.red]; solidP.intensity = 1
let solidOut = EffectEngine.render(EffectProgram(name: "s", layers: [EffectLayer(params: solidP)]), context: ctx, time: 3)
check(solidOut.count == 40 && solidOut.values.allSatisfy { $0 == .red }, "effetti: statico, un colore per pixel logico")
var scanP = EffectParams(); scanP.kind = .scanFrontBack; scanP.colors = [.red, .black]; scanP.intensity = 1; scanP.speed = 0.5; scanP.width = 0.1
let s0 = EffectEngine.render(EffectProgram(name: "scan", layers: [EffectLayer(params: scanP)]), context: ctx, time: 0.5)
let s1 = EffectEngine.render(EffectProgram(name: "scan", layers: [EffectLayer(params: scanP)]), context: ctx, time: 1.2)
func brightestPixel(_ m: [LEDKey: RGB]) -> Int { m.max { $0.value.r < $1.value.r }!.key.pixel }
check(brightestPixel(s1) > brightestPixel(s0), "effetti: la scansione avanza lungo l'asse", "\(brightestPixel(s0)) → \(brightestPixel(s1))")
check(EffectEngine.render(EffectProgram(name: "scan", layers: [EffectLayer(params: scanP)]), context: ctx, time: 0.5) == s0, "effetti: deterministico")
var rb = EffectParams(); rb.kind = .rainbow; rb.intensity = 1
let rbOut = EffectEngine.render(EffectProgram(name: "rb", layers: [EffectLayer(params: rb)]), context: ctx, time: 0)
check(Set(rbOut.values).count > 10, "effetti: arcobaleno varia nello spazio")
// Pixel 20 a Y: una copia sul lato sinistro (rosso), una sul frontale (blu) → media
var leftRed = EffectParams(); leftRed.kind = .solid; leftRed.colors = [.red]; leftRed.intensity = 1
var rightBlue = EffectParams(); rightBlue.kind = .solid; rightBlue.colors = [.blue]; rightBlue.intensity = 1
let zoned = EffectEngine.render(EffectProgram(name: "z", layers: [EffectLayer(zone: .left, params: leftRed), EffectLayer(zone: .front, params: rightBlue)]), context: ctx, time: 0)
check(zoned[LEDKey(controller: ctrl, pixel: 20)] == RGB(r: 128, g: 0, b: 128), "effetti: pixel a Y con zone diverse = colore medio",
      "\(String(describing: zoned[LEDKey(controller: ctrl, pixel: 20)]))")
check(zoned[LEDKey(controller: ctrl, pixel: 10)] == .red, "effetti: livello per zona")
var prog = EffectProgram(name: "p", layers: [EffectLayer(params: solidP)])
prog.paint[LEDKey(controller: ctrl, pixel: 5)] = .green
check(EffectEngine.render(prog, context: ctx, time: 0)[LEDKey(controller: ctrl, pixel: 5)] == .green, "effetti: pittura sopra i livelli")
var po = EffectParams(); po.kind = .powerOn; po.colors = [.red]; po.intensity = 1; po.speed = 1
let poStart = EffectEngine.render(EffectProgram(name: "po", layers: [EffectLayer(params: po)]), context: ctx, time: 0)
let poEnd = EffectEngine.render(EffectProgram(name: "po", layers: [EffectLayer(params: po)]), context: ctx, time: 2)
check(poStart.values.filter { $0 != .black }.count < 5 && poEnd.values.allSatisfy { $0 == .red || $0.r > 200 }, "effetti: accensione progressiva")
let grad = EffectEngine.gradient(keys: Set((1..<40).map { LEDKey(controller: ctrl, pixel: $0) }), context: ctx, axis: .frontBack, from: .red, to: .blue)
check(grad[LEDKey(controller: ctrl, pixel: 1)] == .red && grad[LEDKey(controller: ctrl, pixel: 39)] == .blue, "gradiente lungo l'asse")
check(EffectEngine.hsv(0, 1, 1) == .red && EffectEngine.hsv(2.0 / 3.0, 1, 1) == .blue, "hsv")
if let data = try? JSONEncoder().encode(prog), let back = try? JSONDecoder().decode(EffectProgram.self, from: data) {
    check(back == prog, "programma effetti: salvataggio JSON")
} else { check(false, "programma effetti: salvataggio JSON") }

// MARK: Catalogo effetti completo
check(EffectKind.allCases.count >= 45, "effetti: catalogo completo", "\(EffectKind.allCases.count)")
var allEffectsOK = true
var failingEffect = ""
for kind in EffectKind.allCases {
    var prm = EffectParams()
    prm.kind = kind
    prm.colors = kind.defaultColors
    prm.intensity = 1
    let pr = EffectProgram(name: kind.label, layers: [EffectLayer(params: prm)])
    for tt in [0.0, 0.37, 1.3, 7.7, 123.4] {
        let a = EffectEngine.render(pr, context: ctx, time: tt)
        let b = EffectEngine.render(pr, context: ctx, time: tt)
        if a.count != 40 || a != b { allEffectsOK = false; failingEffect = kind.rawValue }
    }
    if kind.label.isEmpty || kind.icon.isEmpty || kind.defaultColors.isEmpty { allEffectsOK = false; failingEffect = kind.rawValue }
}
check(allEffectsOK, "effetti: ognuno produce un colore per pixel ed è deterministico", failingEffect)
for kind in EffectKind.allCases where kind != .solid && kind != .gradient && kind != .lightning {
    var prm = EffectParams(); prm.kind = kind; prm.colors = kind.defaultColors; prm.intensity = 1; prm.speed = 0.7
    let pr = EffectProgram(name: "", layers: [EffectLayer(params: prm)])
    var frames = Set<[RGB]>()
    for k in 0..<12 {
        let m = EffectEngine.render(pr, context: ctx, time: Double(k) * 0.43)
        frames.insert((0..<40).map { m[LEDKey(controller: ctrl, pixel: $0)] ?? .black })
    }
    if frames.count < 2 && kind != .powerOn && kind != .powerDown { allEffectsOK = false; failingEffect = "statico: \(kind.rawValue)" }
}
check(allEffectsOK, "effetti animati: cambiano nel tempo", failingEffect)
var bounceP = EffectParams(); bounceP.kind = .bounce; bounceP.colors = [.red, .black]; bounceP.intensity = 1; bounceP.speed = 0.5; bounceP.width = 0.15
let bp = EffectProgram(name: "", layers: [EffectLayer(params: bounceP)])
let b1 = brightestPixel(EffectEngine.render(bp, context: ctx, time: 1.0)), b2 = brightestPixel(EffectEngine.render(bp, context: ctx, time: 2.0))
check(b1 > 30 && b2 < 10, "supercar: va e torna", "\(b1) \(b2)")
var polP = EffectParams(); polP.kind = .police; polP.colors = [.red, .blue]; polP.intensity = 1; polP.axis = .frontBack; polP.speed = 1
let pol = EffectEngine.render(EffectProgram(name: "", layers: [EffectLayer(params: polP)]), context: ctx, time: 0.02)
check(pol.values.contains(.red) || pol.values.contains(.blue), "polizia: lampeggi rosso/blu")
check(abs(EffectEngine.valueNoise(1.2, 3.4, 5.6) - EffectEngine.valueNoise(1.2, 3.4, 5.6)) < 1e-12
      && (0...1).contains(EffectEngine.valueNoise(0.3, 9.1, -2.2)), "rumore deterministico in 0…1")
check(EffectEngine.paletteLinear([.red, .blue], 0) == .red && EffectEngine.paletteLinear([.red, .blue], 1) == .blue, "tavolozza lineare")

// MARK: Forma dell'auto (modello provvisorio)
check(abs(CarShape.topY(-0.5) - 1.415) < 0.02, "forma: tetto a 1,41 m")
check(abs(CarShape.topY(2.015) - 0.62) < 0.01 && CarShape.topY(1.5) < 0.95, "forma: muso e cofano bassi")
check(abs(CarShape.bottomY(CarShape.frontAxle) - (CarShape.wheelRadius + CarShape.archRadius)) < 0.01, "forma: passaruota sopra la ruota")
check(CarShape.isCabin(-0.5) && !CarShape.isCabin(1.5), "forma: abitacolo e cofano")
check(CarShape.stations.count > 50 && CarShape.halfSection(0).count == 12, "forma: sezioni")
var maxW = 0.0
for x in CarShape.stations { for p in CarShape.halfSection(x) { maxW = max(maxW, p.z) } }
check(maxW <= CarDimensions.width / 2 + 0.01, "forma: larghezza entro 1,74 m", "\(maxW)")
var monotoneOK = true
let profileCtrl: [(Double, Double)] = [(-1.0, 0.0), (0.0, 1.0), (1.0, 1.0), (2.0, 0.0), (3.0, 0.2)]
for i in 0...300 {
    let x0 = -1.0 + Double(i) * 0.0133
    let y0 = CarShape.interp(profileCtrl, x0)
    if y0 < -1e-9 || y0 > 1.0 + 1e-9 { monotoneOK = false }   // nessuna oscillazione oltre i punti
}
check(monotoneOK, "forma: interpolazione senza oscillazioni")

// MARK: UUID (bug 2.0: iOS presenta FFF0 nella forma lunga)
check(IdealUUID.normalize("0000FFF0-0000-1000-8000-00805F9B34FB") == "FFF0", "uuid: forma lunga → corta")
check(IdealUUID.normalize("fff0") == "FFF0", "uuid: minuscole")
check(IdealUUID.normalize(IdealUUID.command) == IdealUUID.command, "uuid: 128 bit proprietario invariato")
check(CharacteristicRole.of("0000AE01-0000-1000-8000-00805F9B34FB") == .otaWrite, "uuid: AE01 lunga resta bloccata")

// MARK: Convenzione assi (2.3: sinistra = −z come glTF/SceneKit)
check(AxisFrame.app.toApp(SIMD3(1, 2, 3)) == SIMD3(1, 2, 3) && !AxisFrame.app.isMirror, "assi: sistema app invariato")
let zUp = AxisFrame(front: SIMD3(0, -1, 0), up: SIMD3(0, 0, 1), left: SIMD3(1, 0, 0))   // es. Blender con auto verso −Y
check(zUp.isValid && zUp.toApp(SIMD3(0, -2, 1)) == SIMD3(2, 1, 0) && zUp.toApp(SIMD3(1, 0, 0)) == SIMD3(0, 0, -1), "assi: conversione da z-alto")
check(AxisFrame(front: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0), left: SIMD3(0, 0, 1)).isMirror, "assi: sinistra +Z è una riflessione")
check(AxisFrame.axis("-z") == SIMD3(0, 0, -1) && AxisFrame.axis("+X") == SIMD3(1, 0, 0) && AxisFrame.axis("W") == nil, "assi: lettura stringhe")

// MARK: Layout LED di progetto
let layoutJSON = """
{"schema_version":1,"coordinate_system":{"format":"glTF","unit":"meter","up":"+Y","vehicle_front":"+X","vehicle_left":"-Z"},
 "led_index_base":0,"physical_led_count":6,"topology":"mirrored_y","controllers":[
 {"id":"A","address_count":2,"physical_led_count":4,"branch_count":2,"addresses":[
   {"index":0,"zone":"tetto","targets":[{"branch":"left","position":[-1.0,1.4,-0.3]},{"branch":"right","position":[-1.0,1.4,0.3]}]},
   {"index":1,"zone":"tetto","targets":[{"branch":"left","position":[-0.9,1.4,-0.3]},{"branch":"right","position":[-0.9,1.4,0.3]}]}]},
 {"id":"B","address_count":3,"addresses":[{"index":2,"zone":"cofano","targets":[{"position":[1.5,0.9,-0.2]},{"position":[1.5,0.9,0.2]}]}]}]}
"""
do {
    let r = try LEDLayoutImport.parse(Data(layoutJSON.utf8))
    check(r.controllers.count == 2 && r.controllers[0].addressCount == 2 && r.controllers[1].addressCount == 3, "layout: centraline e indirizzi")
    check(r.physicalCount == 6 && r.logicalCount == 3, "layout: LED fisici e pixel logici")
    let left0 = r.points.first { $0.controller == 0 && $0.pixel == 0 && $0.branch == "left" }
    check(left0?.position == SIMD3(-1.0, 1.4, -0.3) && ZoneClassifier.zone(of: SIMD3(0, 0.6, left0!.position.z)) == .left, "layout: ramo sinistro resta a −z (sinistra)")
    check(r.points.filter { $0.controller == 1 }.allSatisfy { $0.pixel == 2 && $0.zone == "cofano" }, "layout: zona e indice")
    check(r.controllers[1].branches == 2, "layout: copie a Y dedotte dai target")
    check(r.warnings.contains { $0.contains("B") }, "layout: avviso indirizzi senza posizione")
} catch { check(false, "layout: lettura", "\(error)") }
func layoutFails(_ json: String) -> LEDLayoutImport.Failure? {
    do { _ = try LEDLayoutImport.parse(Data(json.utf8)); return nil } catch { return error as? LEDLayoutImport.Failure }
}
check(layoutFails(#"{"controllers":[{"id":"A","addresses":[{"index":0,"targets":[]},{"index":0,"targets":[]}]}]}"#) == .duplicate("A", 0), "layout: indirizzo ripetuto rifiutato")
check(layoutFails(#"{"controllers":[{"id":"A","address_count":401,"addresses":[]}]}"#) == .tooManyAddresses("A", 401), "layout: oltre 400 indirizzi rifiutato")
check(layoutFails(#"{"controllers":[{"id":"A","addresses":[{"index":0,"targets":[{"position":[0,1]}]}]}]}"#) == .badPosition("A", 0), "layout: posizione incompleta rifiutata")
check(layoutFails(#"{"controllers":[{"id":"A","addresses":[{"index":0,"targets":[{"position":[50,0,0]}]}]}]}"#) == .badPosition("A", 0), "layout: posizione fuori dall'auto rifiutata")
check(layoutFails(#"{"controllers":[]}"#) == .noControllers, "layout: file vuoto")
check(layoutFails(#"{"coordinate_system":{"up":"+Y","vehicle_front":"+Y"},"controllers":[{"id":"A","addresses":[]}]}"#) == .badAxes, "layout: assi doppi rifiutati")
if let one = try? LEDLayoutImport.parse(Data(#"{"led_index_base":1,"controllers":[{"id":"A","addresses":[{"index":1,"targets":[{"position":[0,1,0]}]}]}]}"#.utf8)) {
    check(one.points.first?.pixel == 0, "layout: base indice 1 convertita")
} else { check(false, "layout: base indice 1") }

// MARK: Modello glTF binario
func makeGLB(json: String, bin: [UInt8]) -> Data {
    var j = Array(json.utf8); while j.count % 4 != 0 { j.append(0x20) }
    var b = bin; while b.count % 4 != 0 { b.append(0) }
    func le(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)] }
    var out: [UInt8] = Array("glTF".utf8) + le(2) + le(UInt32(12 + 8 + j.count + 8 + b.count))
    out += le(UInt32(j.count)) + le(0x4E4F534A) + j
    out += le(UInt32(b.count)) + le(0x004E4942) + b
    return Data(out)
}
var triBin: [UInt8] = []
for f in [Float(0), 0, 0, 1, 0, 0, 0, 1, 0] { let v = f.bitPattern; triBin += [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)] }
triBin += [0, 0, 1, 0, 2, 0, 0, 0]
let triJSON = """
{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0,1]}],
 "nodes":[{"name":"Carrozzeria","mesh":0,"translation":[0,1,0]},{"name":"LED_A_000_left","mesh":0}],
 "meshes":[{"primitives":[{"attributes":{"POSITION":0},"indices":1,"material":0}]}],
 "materials":[{"name":"Vernice","pbrMetallicRoughness":{"baseColorFactor":[0.1,0.2,0.3,1],"metallicFactor":0.7},"emissiveFactor":[1,0,0],"extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":3}}}],
 "accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},{"bufferView":1,"componentType":5123,"count":3,"type":"SCALAR"}],
 "bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":6}],
 "buffers":[{"byteLength":44}]}
"""
let triGLB = makeGLB(json: triJSON, bin: triBin)
do {
    let m = try GLTFModel.load(triGLB, skipNode: { $0.hasPrefix("LED_") })
    check(m.parts.count == 1 && m.skippedNodes == 1, "glb: nodi LED esclusi")
    check(m.parts[0].positions == [SIMD3(0, 1, 0), SIMD3(1, 1, 0), SIMD3(0, 2, 0)], "glb: traslazione del nodo applicata")
    check(m.parts[0].indices == [0, 1, 2], "glb: indici a 16 bit")
    check(m.materials[0].metallic == 0.7 && m.materials[0].roughness == 1 && m.materials[0].emissiveStrength == 3, "glb: materiale PBR")
    let mir = try GLTFModel.load(triGLB, frame: AxisFrame(front: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0), left: SIMD3(0, 0, 1)))
    check(mir.parts.count == 2 && mir.parts[0].indices == [0, 2, 1], "glb: riflessione inverte i triangoli")
} catch { check(false, "glb: lettura", "\(error)") }
check((try? GLTFModel.load(Data("ciao".utf8))) == nil, "glb: file non glb rifiutato")
var broken = [UInt8](triGLB); broken[broken.count - 4] = 9   // terzo indice → vertice 9 inesistente
check((try? GLTFModel.load(Data(broken))) == nil, "glb: indici fuori intervallo rifiutati")
check((try? GLTFModel.load(makeGLB(json: triJSON.replacingOccurrences(of: "\"buffers\":[{", with: "\"extensionsRequired\":[\"KHR_draco_mesh_compression\"],\"buffers\":[{"), bin: triBin))) == nil,
      "glb: compressione Draco segnalata come non supportata")

// MARK: File reali del progetto (se presenti nel repository)
if let data = FileManager.default.contents(atPath: "Resources/Audi_A1_LED1600.json") {
    if let r = try? LEDLayoutImport.parse(data) {
        check(r.controllers.count == 4 && r.physicalCount == 1600 && r.logicalCount == 800, "progetto A1: 4 × 200 pixel, 1600 LED")
        check(r.controllers.allSatisfy { $0.addressCount == 200 && $0.branches == 2 } && r.warnings.isEmpty, "progetto A1: pacchi a Y completi", r.warnings.joined(separator: "; "))
        check(r.undeclaredJumps.isEmpty, "progetto A1 S-Line: nessun tratto oltre il passo di 10 cm senza prolunga",
              r.undeclaredJumps.prefix(5).map { "\($0.controller)/\($0.index) \(String(format: "%.2f", $0.meters))" }.joined(separator: ", "))
        check(r.leadCount > 0 && r.leadCount <= 24, "progetto A1 S-Line: prolunghe dichiarate e poche", "\(r.leadCount)")
        let zonesUsed = Set(r.points.compactMap { $0.zone })
        check(zonesUsed == Set(AdaptiveEffects.Zone.allCases.map { $0.rawValue }), "progetto A1 S-Line: tutte e 9 le zone presenti", "\(zonesUsed.sorted())")
        let lefts = r.points.filter { $0.branch == "left" }
        check(!lefts.isEmpty && lefts.allSatisfy { $0.position.z <= 0 }, "progetto A1: ramo sinistro sul lato sinistro")
    } else { check(false, "progetto A1: layout leggibile") }
}
if let data = FileManager.default.contents(atPath: "Resources/Audi_A1_LED1600.glb") {
    do {
        let m = try GLTFModel.load(data, skipNode: { $0.hasPrefix("LED_") })
        check(m.skippedNodes == 1600 && m.triangleCount > 400_000, "progetto A1 S-Line: modello letto senza i 1600 marcatori", "\(m.skippedNodes) \(m.triangleCount)")
        check(abs(m.boundsMin.y) < 0.01 && abs(m.boundsMax.x - m.boundsMin.x - 4.03) < 0.05 && m.boundsMax.y < 1.45,
              "progetto A1 S-Line: a terra, lungo ~4,03 m, alto ~1,40 m", "\(m.boundsMin) \(m.boundsMax)")
        check(m.materials.contains { $0.name.contains("Python_Yellow") && $0.clearcoat > 0 } || m.materials.contains { $0.name.contains("Python_Yellow") },
              "progetto A1 S-Line: vernice carrozzeria riconoscibile")
        // Ogni LED del layout sta sulla carrozzeria del modello (entro 8 cm dal suo ingombro).
        if let lay = FileManager.default.contents(atPath: "Resources/Audi_A1_LED1600.json").flatMap({ try? LEDLayoutImport.parse($0) }) {
            let lo = SIMD3<Double>(m.boundsMin) - 0.08, hi = SIMD3<Double>(m.boundsMax) + 0.08
            check(lay.points.allSatisfy { all($0.position .>= lo) && all($0.position .<= hi) }, "progetto A1 S-Line: LED del layout dentro l'ingombro del modello")
        }
    } catch { check(false, "progetto A1: modello", "\(error)") }
}

// MARK: Pacchetto animazioni pre-calcolate
func packJSON(frames: [UInt8], count: Int, loop: Bool, fps: Int = 2, addresses: Int = 2) -> String {
    """
    {"schema_version":1,"pixel_format":"RGB8","packing":"frame_major_rgb","topology":"mirrored_y",
     "controller_order":[{"id":"A","address_count":\(addresses)}],
     "presets":[{"id":"t","name":"Test","fps":\(fps),"frame_count":\(count),"loop":\(loop),"frames_b64":"\(Data(frames).base64EncodedString())"}]}
    """
}
// 3 fotogrammi × 2 indirizzi: rosso/verde, poi grigio 100, poi blu
let packFrames: [UInt8] = [255, 0, 0, 0, 255, 0,  100, 100, 100, 100, 100, 100,  0, 0, 255, 0, 0, 255]
if let pack = try? FramePack.load(Data(packJSON(frames: packFrames, count: 3, loop: true).utf8)), let tp = pack.preset("t") {
    check(pack.frameBytes == 6 && tp.duration == 1.5, "pacchetto: dimensioni e durata")
    check(FramePack.frameIndex(tp, position: 0.6) == 1 && FramePack.frameIndex(tp, position: 1.6) == 0, "pacchetto: loop riparte")
    check(pack.colors(tp, frame: 0) == [[.red, .green]], "pacchetto: colori per indirizzo")
    var half = FramePack.Settings(); half.intensity = 0.5
    check(pack.colors(tp, frame: 1, settings: half)[0][0] == RGB(r: 50, g: 50, b: 50), "pacchetto: intensità")
    var tinted = FramePack.Settings(); tinted.tint = RGB(r: 0, g: 200, b: 255)
    check(pack.colors(tp, frame: 0, settings: tinted)[0][0] == RGB(r: 0, g: 200, b: 255), "pacchetto: colore unico segue la luminosità")
    var crazy = FramePack.Settings(); crazy.speed = 9; crazy.intensity = -3
    check(crazy.clamped.speed == 2 && crazy.clamped.intensity == 0, "pacchetto: limiti velocità/intensità")
    let cA = ControllerConfig(name: "A", bleName: "x", ledCount: 1, order: 0)
    let keyedColors = FramePack.keyed(pack.colors(tp, frame: 0), controllers: [cA])
    check(keyedColors.count == 1 && keyedColors[LEDKey(controller: cA.id, pixel: 0)] == .red, "pacchetto: A → prima centralina, entro i suoi pixel")
} else { check(false, "pacchetto: lettura") }
if let once = try? FramePack.load(Data(packJSON(frames: packFrames, count: 3, loop: false).utf8)), let op = once.preset("t") {
    check(FramePack.frameIndex(op, position: 99) == 2, "pacchetto: senza loop resta sull'ultimo fotogramma")
} else { check(false, "pacchetto: lettura senza loop") }
check((try? FramePack.load(Data(packJSON(frames: packFrames, count: 4, loop: true).utf8))) == nil, "pacchetto: fotogrammi mancanti rifiutati")
check((try? FramePack.load(Data(packJSON(frames: [], count: 1, loop: true, addresses: 401).utf8))) == nil, "pacchetto: oltre 400 indirizzi rifiutato")
if let data = FileManager.default.contents(atPath: "Resources/AudiLightStudio_Effetti.json") {
    if let pack = try? FramePack.load(data) {
        check(pack.presets.count == 60 && pack.controllerIDs == ["A", "B", "C", "D"] && pack.addressCounts == [200, 200, 200, 200],
              "pacchetto A1: 60 animazioni su A–D × 200")
    } else { check(false, "pacchetto A1: leggibile") }
}

// MARK: Allineamento della scansione al progetto e animazioni adattate
let regCtrl = UUID()
var designPts: [EffectPoint] = []
for i in 0..<60 {
    let x = -1.8 + Double(i) * 0.06, y = 0.4 + 0.9 * Double(i % 7) / 7
    designPts.append(EffectPoint(key: LEDKey(controller: regCtrl, pixel: i), position: SIMD3(x, y, -0.8)))
    designPts.append(EffectPoint(key: LEDKey(controller: regCtrl, pixel: i), position: SIMD3(x, y, 0.8)))   // copia a Y
}
// Scansione: auto ruotata di 2 rad, spostata e scala 1,02; le copie a Y arrivano in ordine inverso.
let trueA = CarAlignment(yaw: 2.0, offset: SIMD3(3, -1.2, 5), scale: 1.02)
func inverse(_ a: CarAlignment, _ car: SIMD3<Double>) -> SIMD3<Double> {
    let q = car / a.scale
    let c = cos(a.yaw), s = sin(a.yaw)
    return SIMD3(c * q.x - s * q.z, q.y, s * q.x + c * q.z) + a.offset
}
var scanPts = designPts.reversed().map { EffectPoint(key: $0.key, position: inverse(trueA, $0.position)) }
check(simd_distance(trueA.toCar(scanPts[0].position), designPts.last!.position) < 1e-9, "registrazione: inversa di prova corretta")
// 10 pixel montati diversamente dal progetto (spostati di 60 cm).
for i in 0..<20 { scanPts[i].position += SIMD3(0.6, 0, 0.3) }
if let fit = LayoutRegistration.fit(scan: scanPts, design: designPts) {
    let err = designPts[100...].map { simd_distance(fit.alignment.toCar(inverse(trueA, $0.position)), $0.position) }.max() ?? 1
    check(err < 0.005, "registrazione: ritrova rotazione, posizione e scala", "\(err)")
    check(fit.isGood && fit.total == 60 && fit.used == 50, "registrazione: pixel montati diversamente esclusi", fit.summary)
} else { check(false, "registrazione: stima") }
check(LayoutRegistration.fit(scan: scanPts, design: [EffectPoint(key: LEDKey(controller: UUID(), pixel: 0), position: .zero)]) == nil, "registrazione: nessun pixel in comune")


let adaptiveGolden: [String: String] = [
    "ignition_sweep": "88d4f9000000000000000000000000000000000000000000000000043761043761043761000000043761043761043761043761043761043761043761043761000000043761043761043761043761043761",
    "ice_scan": "20398919053008021000000007010d07010d07010d07010d07010d07020e3a7ecb21135400000007020e07010d07010d07010d07010d21135410031e07010d00000007010d07010d07010d07010d07010d",
    "ember_flow": "9242101005010f0501000000a93b07220c010f05018b31062b0f020f0501230d02913206000000110601100501c359150f05016624040f05011106014a1a03000000250e020f0501421703100601e36618",
    "aurora": "2e1c6232407b275f770000002d195e11645131447c295d7820094010624d1e686b2d527c0000000c5c4430246b20676e2e507c06462e0439233234762b175b000000295d781c073732397812645205422a",
    "diamond_rain": "01080e01080e5d91ab00000082c8e901090f6da9c6172a3401080e01080e01080e01080e00000001080e1c313c01080e01080e01080e07121a01080e01080e00000001080e01080e01080e01080e80c6e6",
    "golden_welcome": "00000000000000000000000000000000000008060277551fb8822e422a08422a08422a08000000422a08422a08422a08422a08422a08422a08422a08422a08000000422a08422a08422a08422a08422a08",
    "night_shutdown": "250847250847250847000000250847250847250847250847250847000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000",
    "blue_comet": "010c140003062d434c00000000000000000071d8ff01101b010a12000203000101010d170000002b699402192c01090f000204000203000001000000235c85000000010b1400060b000204000101000001",
    "golden_tide": "110b02805515744b0f000000d58c1f1f1403c07d19110b02110b02a86b13140d039b6312000000110b02281a05110b02a76a1385550f8c5a10110b02472d08000000110b029e6819110b025b3a0aac6e14",
    "eclipse": "09021109021109021100000009021109021109021109021109021111031b15041e090211000000090211090211090211090211090211090211090211901a9d00000009021109021113042609021185189c",
    "redline": "6109091c010312010200000060060a200203120102120102120102120102120102750a0b000000130102210303490408120102ff191a120102120102ff211c000000360306a91110140102120102580609",
    "neon_grid": "17284b150f1f1d70c9000000a32467172343150f1f17274a16162b150f1f7d235a1511220000001d70c91723433e2a58171f3c1c1022150f1f9885ff7d1f53000000161428150f1f1c6cc3150f1f872058",
    "tidal": "0d746b0e73510c634a0000000542710a6fa8010b1311a2b80a575504386107599d075c9f0000000b5b43052a2913afba021523053c6913b5cb06323210898200000008423e13b5cc04222013bcdb06528b",
    "ultraviolet": "47437f7c1bf247427f0000003a3768120422420f8046417f3c286e46427f12042249108d0000003619677d1bf2231a4147437f45447b51119d12042350119b000000190c2f5512a51204224f119a120423",
    "crystal": "251b44251b431e1a3700000010171b0f161a1a192e262445241b4311171c12191e251b45000000251b442b234e1d193416182611171d77b0ca161827201a3b0000007592cc231b4014182410171b405e6c",
    "citrus": "11794811824e69611f00000053571f46511fb28c25145732655f1f384d2146511f13955a000000128a5311824e15a06018512d13935848521f58591f128c5400000011804d10774815a2621e4c28128a53",
    "orbit": "0f214e0d0d2a0f27590000000d03190d03190d03191404283e0d781b06351104211e063b0000000d03190d03190d03190e0f2e1355a94f119a380c6d0f031e0000000d03190d041b0e183f1464c30d061e",
    "heartbeat": "210204210204220204000000240204230204210204210204210204210204210204210204000000210204210204210204210204210204210204210204210204000000210204210204210204210204210204",
    "night_city": "716eb843478c2352980000002552972452976c488d5f3d817f33768168b272367995296c000000932a6d942a6c5c498f5b3e823b4b908a2e70ad519997296b0000007435797634783c69b2507ac53c7ac5",
    "galaxy": "12255865a1e5391b860000001225581225588454f55813ab12255896a7ff281f734c169d000000202169524db4122558122559301d7b1225581225581f21680000001225581225583e198d291f745b91d3",
    "collision": "0760a8000203000000000000000000000000000000021d32065596050102000000000000000000000000000000000000000000080104000000000000000000000000000000000000000000000000000000",
    "blueprint": "569cc5050a0d000000000000000000000000000000000000000000032440032440032440000000032440032440032440032440072b47032440032440032440000000032440032440032440032440032440",
    "retro_arcade": "3e64916630a17121a6000000a23d12a23d12a66e22a66e22a66e22a4561aa66b21a66e220000001e8f851e8f857121a67121a67222a3a23d12a23d12a66e220000006e7c4aa66e227121a61e8f857121a6",
    "pillars_to_roof": "1e063a13042614184800000010042014103b1d06381410391f073d11042015042914103900000018052e14123d1004201b6bda10042010042014042614103a0000001905311414411004201c79f3100420",
    "checkered": "4f5668090e1a4b53640000004b53648e98ad404758090e1a090e1a090e1a090e1a4b53640000004b5364090e1a8e98ad8e98ad8e98ad1d22308e98ad7a83970000004b5364090e1a8e98ad8e98ad8e98ad",
    "blue_hour": "0c2577061334091c7c000000040e3d040d330a2186194a7822658b0d27840c278c1c548d000000091e8c091e69071666061253091d870c2574061132091c7e000000040d3b040e360b2286194b7b23688c",
    "twin_trails": "1137711217351b13230000007c4b24b46f2a0c03160c0316113f7f4a2b1e0b03160f112d0000000f20480f1738170d1d25141b41261d5633200b03161014310000000f25520f1b3e190f1e2a171c4c2c1f",
    "meteor": "03071d02061706071e00000002051302051503081f38587c060d2905081a230e58040a27000000100d3f040a2736148603081f02071b250c57030516030a26000000030923030925080b30030a25030922",
    "theater": "3c0d203f184a23084000000023083f2308402c0a2b65165a6015588f545f2308404a10500000006816595f15580200022308405f31550f0316230840360c480000001e07342a094365212f470f4e290942",
    "sunset_exit": "4c0e284b0e284b0e280000004b0e284b0e284b0e284b0e284b0e28000000000000000000000000000000000000000000000000050200000000000000000000000000000000000000000000000000000000",
    "pinstripe": "1c4058000000000000000000061f330000002644560000000109105392b5000000000000000000051d300000000c1d2a000000010910457c9d000000000000000000051d300000000c1e2a000000010910",
    "sill_run": "00010000000000000000000000000000000003130c00000000000000010000000000000000000000000000000002110a00000000000000010000000000000000000000000000000002110a000000000000",
    "wheel_halo": "00000000000000000000000000000000000020133c000000000000000000000000000000000000000000000000221341000000000000000000000000000000000000000000000000180a2e000000000000",
    "roof_rays": "06010c06010c56231900000006010c06010c06010c06010c06010c06010c06010c3e181300000006010c06010c06010c06010c06010c06010c06010c41280900000006010c06010c06010c06010c06010c",
    "tail_fan": "0e01010e01010e01010000000e01010e01010e01010e0101ff37280e01010e01010e01010000000e01010e01010e01010e01013002050e01010e01010e01010000000e01010e01010e01010e0101300205",
    "bonnet_fan": "01080e37575f01080e00000001080e01080e01080e01080e01080e01080e1a524101080e00000001080e01080e01080e01080e01080e01080e1a4d3e01080e00000001080e01080e01080e01080e01080e",
    "glass_frame": "00070b0003052a3f470000000002032a3f470109102a3f47010d180005090109104b707f000000010e19527a8b01080f7db9d300030500060b010a12588294000000010e185f8da101070d74acc4000204",
    "rapid_trace": "19c58b00000000000000000000020300000000060b0217270a595900000000020407434c0000000000001ad497000000000000000000000305010d161bd99b000000000000000000000000000000000000",
    "flare_arch": "1407011407011407010000001407011407014b2606140701140701140701140701140701000000140701140701140701140701140701140701140701140701000000140701140701150701140701140701",
    "panels": "6332ba0f031d4c10940000001207226739c24c10940f031d4e14970f031d5713a95814ab0000005713a90f031d140b266b31cb0f031d0f031d28094e4a3b8800000028094e0f041e0f031d341a621a1430",
    "zipper": "25061317040b1c0e06000000ad6c150901052607132906158a461fa26317321211b36b1b0000001d040ed17a210d0802030101090104a26317321211b36b1b0000001d040ed17a210d0802030101090104",
    "outward": "00040700000000000000000015a26e0000000000000000000005090000000c6a6701070c000000000000000000032c4b149a680000000000000c6a6701070c000000000000000000032c4b149a68000000",
    "fold": "0000000000000000000000002f0a5c04010800000000000000000003010519053055319f00000000000000000047158802000400000003010519053055319f000000000000000000471588020004000000",
    "rain_up": "000000000000000408000000000203010b13000000000000031e2e00000000000000050a000000000204010c15000000000000032331000000000000000000000000000000000000000000000203000204",
    "laser_drift": "00000000000018052f0000000000000000003e0d7900000002000419052e00000018052f00000000000005010acb0a15210740000000000000440f840a021300000000000000000000000006010c7b0612",
    "moire": "293d4613030a618fa30000000101013c091e14030a440a22283b43a91a564567758d1647000000020001537b8d22333a39545f0301020406070501022130370000002c424b0000009116490d1416030506",
    "slow_magma": "d82e17ff7025ff772600000067050bff70254b0408b81e143f03071a0103230204ff7926000000320205340206ff6d241a0103ff5c218f0d0fed381aff4a1d000000480308ff6c246a050b7f080d5c040a",
    "paper_lantern": "6e4d209d6d2da1742d000000a0732d9f712d9f732d835e259c6b2d2b1f0c261a0b7d5724000000472617763f26742f28755421704a21704f209d6e2da0742d000000a0732d9e702da0732d805c249c692d",
    "snow_field": "233b48141f254e7d94000000517c9114252f15314515354c1b405a153247163850163a5400000015354c15334814273314232b141f251639531b415c437a9b000000152b3a192f3c141f24141d21141e22",
    "prismatic": "1e7f4a31592f19965a0000001d5855179e635e15ad3826776316bc53157a5d15aa6216bb000000bb42098c301419985b983d0b227141b03d0a8d3014ba410900000037522a863b0d1871561b8b5217875b",
    "city_show": "7669b2494589215399000000235398225398604287584084793477314e933e498e686ab4000000902b6e933275882e718b2d706f377a140e1e867ae96d1b4a000000151226140d1e1a5daa140d1e761c4f",
    "ice_show": "0d2782091c40081971000000051048030a2c0a1f89153f671d578103092a07186b12378e0000001a4f860b238c1c5375091f8b091d67151b27121f2a143149000000142f45143047143149142e45132b3f",
    "fire_show": "aa1712ff541fff6523000000560409ff78265b040a940e104e040872060c4c0408550409000000fa401b3402054703087f080d3e0307100501120601421703000000230d021005013b1503110601c55815",
    "orbit_show": "0e14370d0923102c610000000d041b0d03190d0319110421400e7d0d03190d0319102e65000000390c6e2408450d031a0d03190d041b300d5f0b0624040923000000040820040822080a2c040922040820",
    "gold_show": "6c44209b672ea0732d0000009d6f2da0742d9a6f2b9168299d702d9d6d2d724d216a2726000000533b1731230e603f1c7f2b2e261b0b191004794c0f6740140000002416060f0a03332108412b0c110a03",
    "prism_show": "5a3f9d7121a67121a6000000a23d12a23d12a66e22a66e22937330a66e22a66e22a66e2200000057449b268588a23d1274239ca23d12274b5d2c6456187a5500000054129c5c16a0a4380a4b136193310f",
    "profile_show": "1c405800000000000000000007203400000026455700000001091033627e000000010102000000051c2f0101020c1e2b01010201091000000000000000000000000001070c00010201101c063e481acf99",
    "branded_intro": "000000000000000000000000000000000000000000000000000000010e19010e19010e19000000010e19010e19152b3a74b8da071723192529192529685732000000192529685732192529685732192529",
    "sendoff": "310b60310b60310b60000000310b60310b60310b60310b60310b60010003010003010003000000010003010003010003010003010003000000000000000000000000000000000000000000000000000000",
    "landmark": "1d795b871551570e380000000902110902110902110902111144390b021209021116694f0000000902110902110b02126a11427512480902110a02127e144d0000000902110c021309031218765712463a",
]

// MARK: Animazioni adattive (porting di Effetti_Adattivi.py, valori di riferimento calcolati dal Python)
func AP(_ x: Double, _ y: Double, _ z: Double, _ zone: AdaptiveEffects.Zone) -> AdaptiveEffects.Point { AdaptiveEffects.Point(position: SIMD3(x, y, z), zone: zone) }
let adaptivePts: [Int: [Int: [AdaptiveEffects.Point]]] = [
    0: [0: [AP(1.95, 0.62, -0.4, .paraurti_anteriore)],
        1: [AP(1.40, 0.95, -0.3, .cofano), AP(1.40, 0.95, 0.3, .cofano)],
        2: [AP(0.90, 1.20, -0.62, .montante_anteriore), AP(-0.5, 1.43, 0.2, .tetto)],
        4: [AP(-0.10, 0.80, -0.86, .fiancata_anteriore)]],
    1: [0: [AP(-0.30, 1.10, 0.8, .montante_centrale)],
        1: [AP(-1.20, 0.55, 0.85, .fiancata_posteriore), AP(-1.25, 0.50, -0.85, .fiancata_posteriore)],
        2: [AP(-1.60, 1.15, 0.6, .montante_posteriore)],
        3: [AP(-1.98, 0.90, 0.1, .portellone)]],
]
let adaptiveEngine = AdaptiveEffects.Engine(addressCounts: [5, 4], points: adaptivePts)
var adaptiveExact = 0, adaptiveTotal = 0, adaptiveWorst = 0, adaptiveWorstID = ""
check(AdaptiveEffects.presets.count == 60 && Set(AdaptiveEffects.presets.map { $0.id }).count == 60, "adattivi: 60 preset distinti")
check(Set(adaptiveGolden.keys) == Set(AdaptiveEffects.presets.map { $0.id }), "adattivi: stessi preset del riferimento")
for p in AdaptiveEffects.presets {
    guard let hex = adaptiveGolden[p.id] else { continue }
    let ref: [UInt8] = stride(from: 0, to: hex.count, by: 2).map { i in
        let a = hex.index(hex.startIndex, offsetBy: i); return UInt8(hex[a..<hex.index(a, offsetBy: 2)], radix: 16)! }
    var mine: [UInt8] = []
    for t in [0.37, 2.9, 7.3] { for row in adaptiveEngine.frame(p, elapsed: t) { for c in row { mine += [c.r, c.g, c.b] } } }
    for (a, b) in zip(mine, ref) {
        adaptiveTotal += 1
        if a == b { adaptiveExact += 1 }
        let d = abs(Int(a) - Int(b)); if d > adaptiveWorst { adaptiveWorst = d; adaptiveWorstID = p.id }
    }
    if mine.count != ref.count { adaptiveWorst = 999; adaptiveWorstID = p.id + " (lunghezza)" }
}
check(adaptiveWorst <= 1 && Double(adaptiveExact) >= 0.99 * Double(adaptiveTotal), "adattivi: identici al riferimento Python",
      "\(adaptiveExact)/\(adaptiveTotal) esatti, scarto massimo \(adaptiveWorst) in \(adaptiveWorstID)")
// Test di accettazione della specifica
let waveP = AdaptiveEffects.preset("ignition_sweep")!
func firstLit(_ e: AdaptiveEffects.Engine, _ c: Int, _ k: Int) -> Double {
    for n in 0..<60 { let f = e.frame(waveP, elapsed: Double(n) / 24)[c][k]; if Int(f.r) + Int(f.g) + Int(f.b) > 300 { return Double(n) / 24 } }
    return -1
}
var moved = adaptivePts; moved[1]![1] = [AP(1.45, 0.92, -0.3, .cofano), AP(-1.25, 0.50, -0.85, .fiancata_posteriore)]
let tSide = firstLit(adaptiveEngine, 1, 1), tHood = firstLit(AdaptiveEffects.Engine(addressCounts: [5, 4], points: moved), 1, 1)
check(tSide >= 0 && tHood >= 0 && tHood < tSide, "adattivi: spostare un punto sul cofano anticipa l'onda", "\(tSide) → \(tHood)")
let hole = adaptiveEngine.frame(AdaptiveEffects.preset("aurora")!, elapsed: 1.3)
check(hole[0][3] == .black && hole[0].count == 5 && hole[0][4] != .black, "adattivi: indirizzo senza punti spento, i successivi mantengono l'indice")
check(AdaptiveEffects.pmod(-0.25, 1) == 0.75 && AdaptiveEffects.add(SIMD3(0.5, 1.5, 300)) == SIMD3(0, 2, 255), "adattivi: resto e arrotondamento come Python")

// MARK: Correzione manuale delle zone (2.7)
let zA = ControllerConfig(name: "A", bleName: "a", ledCount: 200, order: 0)
let zB = ControllerConfig(name: "B", bleName: "b", ledCount: 200, order: 1)
let b57 = LEDKey(controller: zB.id, pixel: 57)
var zMap = CarMap(name: "Prova zone", leds: [
    PhysicalLED(key: b57, world: SIMD3(1.40, 0.95, -0.30), confidence: 1, views: 2, part: "cofano"),
    PhysicalLED(key: b57, world: SIMD3(-0.20, 0.80, -0.86), confidence: 1, views: 2, part: "cofano"),
    PhysicalLED(key: LEDKey(controller: zB.id, pixel: 56), world: SIMD3(-0.15, 0.80, -0.86), confidence: 1, views: 2),
    PhysicalLED(key: LEDKey(controller: zB.id, pixel: 58), world: SIMD3(-0.25, 0.80, -0.86), confidence: 1, views: 2),
    PhysicalLED(key: LEDKey(controller: zA.id, pixel: 0), world: SIMD3(-1.9, 0.9, 0), confidence: 1, views: 2, part: "portellone"),
])
let firstID = zMap.leds[0].id, secondID = zMap.leds[1].id
let before = zMap.leds
check(zMap.zone(of: zMap.leds[0], design: nil) == .cofano && zMap.zone(of: zMap.leds[1], design: nil) == .cofano, "zone: B/57 parte con entrambi i punti in Cofano")
check(zMap.setZone(.fiancata_anteriore, for: [secondID]) == 1, "zone: cambia solo il secondo punto")
let zURL = FileManager.default.temporaryDirectory.appendingPathComponent("carmaps-test-\(UUID().uuidString).json")
try? CarMapArchive.save([zMap], to: zURL)
let reopened = CarMapArchive.load(zURL).first
if let r = reopened, let p1 = r.leds.first(where: { $0.id == firstID }), let p2 = r.leds.first(where: { $0.id == secondID }) {
    check(r.zone(of: p1, design: nil) == .cofano && r.zone(of: p2, design: nil) == .fiancata_anteriore, "zone: dopo la riapertura le due zone di B/57 restano distinte")
    check(r.leds.map { $0.world } == before.map { $0.world } && r.leds.map { $0.key } == before.map { $0.key } && r.leds.map { $0.part } == before.map { $0.part },
          "zone: coordinate, indirizzi e zona di progetto invariati")
    // Blueprint con le zone corrette
    let bp = AdaptiveEffects.preset("blueprint")!
    let eng = r.adaptiveEngine(controllers: [zB, zA], design: nil)!
    let samples = eng.addresses[1][57]
    check(samples.map { $0.zone } == [.cofano, .fiancata_anteriore], "zone: Blueprint riceve Cofano e Fiancata per i due punti di B/57")
    var allCofano = r; allCofano.resetZone(for: [secondID])
    let engCofano = allCofano.adaptiveEngine(controllers: [zA, zB], design: nil)!
    var everyFrameOK = true, differs = false, singleRGB = true
    for n in 0..<96 {
        let t = Double(n) / 24
        let rows = eng.frame(bp, elapsed: t)
        let u = AdaptiveEffects.Engine.phase(bp, elapsed: t)
        let cands = samples.map { bp.effect(u, $0) }
        let best = cands.first { max($0.x, $0.y, $0.z) == cands.map { max($0.x, $0.y, $0.z) }.max()! }!
        let expected = RGB(r: UInt8(best.x), g: UInt8(best.y), b: UInt8(best.z))
        if rows[1][57] != expected { everyFrameOK = false }
        if rows[1].count != 200 || rows[0].count != 200 { singleRGB = false }
        let keyed = FramePack.keyed(rows, controllers: [zA, zB])
        // Anteprima: entrambi i punti fisici leggono il colore dello stesso indirizzo.
        let shown = r.leds.filter { $0.key == b57 }.map { keyed[$0.key] }
        if Set(shown.map { $0.map { "\($0.r),\($0.g),\($0.b)" } ?? "-" }).count != 1 || shown.count != 2 { everyFrameOK = false }
        if engCofano.frame(bp, elapsed: t)[1][57] != rows[1][57] { differs = true }
    }
    check(everyFrameOK, "zone: Blueprint usa le zone corrette e i due punti di B/57 hanno lo stesso RGB in ogni fotogramma")
    check(singleRGB, "zone: la centralina riceve un RGB per indirizzo (200 slot)")
    check(differs, "zone: la zona corretta cambia davvero l'effetto rispetto a tutto Cofano")
    // Ripristino della zona automatica del secondo punto
    var restored = r
    check(restored.resetZone(for: [secondID]) == 1, "zone: ripristino del secondo punto")
    try? CarMapArchive.save([restored], to: zURL)
    if let rr = CarMapArchive.load(zURL).first, let q2 = rr.leds.first(where: { $0.id == secondID }) {
        check(q2.zoneOverride == nil && rr.zone(of: q2, design: nil) == .cofano && rr.overriddenCount == 0, "zone: ripristinata, il secondo punto torna a Cofano")
    } else { check(false, "zone: riapertura dopo il ripristino") }
} else { check(false, "zone: riapertura del profilo") }
try? FileManager.default.removeItem(at: zURL)
// Selezione lungo la striscia: con la Y segue il ramo vicino, non la copia sul cofano.
let strip = zMap.stripPath(from: zMap.leds[2].id, to: zMap.leds[3].id)
check(strip == [zMap.leds[2].id, secondID, zMap.leds[3].id], "zone: striscia 56→58 prende la copia di B/57 sulla fiancata")
check(zMap.stripPath(from: zMap.leds[2].id, to: zMap.leds[4].id).isEmpty, "zone: striscia solo nella stessa centralina")

// MARK: Controllo del passo della striscia (2.9)
let pitchJSON = """
{"controllers":[{"id":"A","addresses":[
  {"index":0,"targets":[{"branch":"left","position":[0,1,-0.3]}]},
  {"index":1,"targets":[{"branch":"left","position":[0.1,1,-0.3]}]},
  {"index":2,"targets":[{"branch":"left","position":[0.6,1,-0.3]}]},
  {"index":3,"lead_before_m":0.8,"targets":[{"branch":"left","position":[1.4,1,-0.3]}]}]}]}
"""
if let pr = try? LEDLayoutImport.parse(Data(pitchJSON.utf8)) {
    check(pr.jumps.count == 2 && pr.undeclaredJumps.count == 1 && pr.undeclaredJumps[0].index == 2 && pr.leadCount == 1,
          "passo: salto di 50 cm senza prolunga segnalato, quello con prolunga accettato")
    check(pr.warnings.contains { $0.contains("senza prolunga") }, "passo: avviso nel riepilogo di importazione")
} else { check(false, "passo: lettura") }

func Theme_hexTest(_ c: RGB) -> String { String(format: "#%02X%02X%02X", c.r, c.g, c.b) }
// MARK: Redesign 3.0 — Studio, inspector, lavoro offline
var clk = PlaybackClock()
clk.start(); clk.advance(0.4); clk.advance(0.4); clk.pause(); clk.advance(5); let pausedAt = clk.position
clk.resume(); clk.speed = 2; clk.advance(0.25)
check(abs(pausedAt - 0.8) < 1e-9 && abs(clk.position - 1.3) < 1e-9, "orologio: la pausa conserva la posizione, la ripresa continua", "\(pausedAt) \(clk.position)")
clk.advance(3)
check(abs(clk.position - 2.3) < 1e-9, "orologio: passo massimo 0,5 s (niente salti dopo un blocco)", "\(clk.position)")
check(controllerLetter(0) == "A" && controllerLetter(3) == "D", "lettere centraline")

let rdA = ControllerConfig(name: "Pacco A", bleName: "", ledCount: 200, order: 0)
let rdB = ControllerConfig(name: "Pacco B", bleName: "", ledCount: 200, order: 1)
let rKeyL = LEDKey(controller: rdB.id, pixel: 57)
var rMap = CarMap(name: "Profilo", leds: [
    PhysicalLED(key: rKeyL, world: SIMD3(1.5, 0.9, -0.4), confidence: 1, views: 0, part: "cofano", branch: "left"),
    PhysicalLED(key: rKeyL, world: SIMD3(1.5, 0.9, 0.4), confidence: 1, views: 0, part: "cofano", branch: "right"),
    PhysicalLED(key: LEDKey(controller: rdA.id, pixel: 3), world: SIMD3(-1.0, 1.3, -0.2), confidence: 1, views: 0, part: "tetto", branch: "left"),
])
rMap.source = "design"
let offline = ControllerResolver.effective([], map: rMap)
check(offline.count == 2 && offline.allSatisfy { $0.ledCount >= 1 }, "offline: centraline ricavate dalla mappa del profilo", "\(offline.map { $0.ledCount })")
check(ControllerResolver.effective([rdA, rdB], map: rMap).map { $0.id } == [rdA.id, rdB.id], "offline: con centraline configurate non aggiunge nulla")
check(MapSource(rMap) == .design && MapSource(nil) == .none, "origine posizioni: progetto / nessuna")

let lID = rMap.leds[0].id, rID = rMap.leds[1].id
let colorsNow: [LEDKey: RGB] = [rKeyL: RGB(r: 120, g: 234, b: 193)]
if let ins = LEDInspection.make(map: rMap, ledID: lID, controllers: [rdA, rdB], colors: colorsNow, design: nil) {
    check(ins.addressLabel == "B/57" && ins.branch == .left && ins.twinID == rID && ins.copies == 2, "inspector: B/57, ramo sinistro, copia sul ramo opposto")
    check(ins.zone == .cofano && ins.origin == .layout && ins.rgb == RGB(r: 120, g: 234, b: 193) && Theme_hexTest(ins.rgb!) == "#78EAC1",
          "inspector: zona automatica dal progetto e RGB corrente")
} else { check(false, "inspector: creazione") }
// Percorso completo: zona solo del ramo sinistro, salva, riapri, colori condivisi, un solo RGB.
rMap.setZone(.fiancata_anteriore, for: [lID])
let rURL = FileManager.default.temporaryDirectory.appendingPathComponent("profilo-\(UUID().uuidString).json")
try? CarMapArchive.save([rMap], to: rURL)
if let back = CarMapArchive.load(rURL).first {
    let insL = LEDInspection.make(map: back, ledID: lID, controllers: [rdA, rdB], colors: colorsNow, design: nil)
    let insR = LEDInspection.make(map: back, ledID: rID, controllers: [rdA, rdB], colors: colorsNow, design: nil)
    check(insL?.zone == .fiancata_anteriore && insL?.origin == .manual && insR?.zone == .cofano && insR?.origin == .layout,
          "percorso B/57: sinistro manuale, destro conserva la propria zona dopo la riapertura")
    check(insL?.rgb != nil && insL?.rgb == insR?.rgb, "percorso B/57: i due punti mostrano lo stesso colore finale")
    let eng = back.adaptiveEngine(controllers: [rdA, rdB], design: nil)!
    let bp = AdaptiveEffects.preset("blueprint")!
    var oneRGB = true
    for n in 0..<48 {
        let rows = eng.frame(bp, elapsed: Double(n) / 24)
        if rows.count != 2 || rows[1].count != 200 { oneRGB = false }
        let split = FrameSplitter.split(FramePack.keyed(rows, controllers: [rdA, rdB]), controllers: [rdA, rdB])
        if split[rdB.id]?.count != 200 { oneRGB = false }
    }
    check(oneRGB && eng.addresses[1][57].map { $0.zone } == [.fiancata_anteriore, .cofano], "percorso B/57: un solo RGB per indirizzo, zone per punto")
} else { check(false, "percorso B/57: riapertura") }
try? FileManager.default.removeItem(at: rURL)
// Scansione parziale: meno di 1.600 punti, indirizzi mancanti spenti, numerazione invariata.
var partialLEDs: [PhysicalLED] = []
for px in 0..<30 where !(10...19).contains(px) {
    partialLEDs.append(PhysicalLED(key: LEDKey(controller: rdA.id, pixel: px), world: SIMD3(-1.0 + Double(px) * 0.05, 1.3, -0.2), confidence: 1, views: 2))
}
let partialMap = CarMap(name: "Parziale", leds: partialLEDs)
let pEng = partialMap.adaptiveEngine(controllers: ControllerResolver.effective([], map: partialMap), design: nil)!
let pRows = pEng.frame(AdaptiveEffects.preset("aurora")!, elapsed: 1.0)
check(MapSource(partialMap) == .scan && (10...19).allSatisfy { pRows[0][$0] == .black && pEng.addresses[0][$0].isEmpty } && pEng.addresses[0][20].first?.i == 20 && pRows[0][20] != .black,
      "scansione parziale: indirizzi mancanti spenti, i successivi mantengono il numero")

// MARK: Adaptive Y (3.1)
var okRound = true
for c in [SIMD3<Double>(255, 0, 0), SIMD3(0, 255, 0), SIMD3(0, 0, 255), SIMD3(120, 234, 193), SIMD3(7, 1, 13), SIMD3(255, 255, 255), SIMD3(0, 0, 0)] {
    let back = OKLab.to(OKLab.from(c))
    if abs(back.x - c.x) > 1 || abs(back.y - c.y) > 1 || abs(back.z - c.z) > 1 { okRound = false }
}
check(okRound, "Adaptive Y: OKLab andata e ritorno")
let ayRed = SIMD3<Double>(255, 0, 0), ayBlue = SIMD3<Double>(0, 0, 255), ayDark = SIMD3<Double>(10, 10, 10)
check(AdaptiveY.error(ideals: [ayRed, ayRed], shared: ayRed) == 0 && AdaptiveY.conflict([ayRed, ayBlue]) > 50, "Adaptive Y: errore nullo su copie uguali, conflitto alto rosso/blu")
// Due colori con la stessa luminosità percepita: la media non perde picchi e non è peggio di una copia.
let ayP = OKLab.to(SIMD3(0.62, 0.12, 0.02)), ayQ = OKLab.to(SIMD3(0.62, -0.08, -0.10))
let ayMean = AdaptiveY.shared([ayP, ayQ], strategy: .perceptualMean) { .zero }
let ayHi = AdaptiveY.shared([ayRed, ayDark], strategy: .highlightWeighted) { .zero }
check(AdaptiveY.error(ideals: [ayP, ayQ], shared: ayMean) <= AdaptiveY.error(ideals: [ayP, ayQ], shared: ayP) + 1,
      "Adaptive Y: a pari luminosità la media percettiva non è peggio di una copia")
// Rosso contro blu: seguire il rosso (più luminoso) costa meno che spegnerlo nella media → la metrica protegge i picchi.
check(AdaptiveY.error(ideals: [ayRed, ayBlue], shared: ayRed) < AdaptiveY.error(ideals: [ayRed, ayBlue], shared: AdaptiveY.shared([ayRed, ayBlue], strategy: .perceptualMean) { .zero }),
      "Adaptive Y: la metrica penalizza i picchi persi")
check(OKLab.from(ayHi).x > OKLab.from(AdaptiveY.shared([ayRed, ayDark], strategy: .perceptualMean) { .zero }).x, "Adaptive Y: la media pesata conserva il picco")

// Mappe di prova: gemelli speculari (come il progetto) e serpentina non speculare (come il montaggio reale).
func ayEngine(_ pairs: [(SIMD3<Double>, SIMD3<Double>)], zone: AdaptiveEffects.Zone = .fiancata_anteriore) -> AdaptiveEffects.Engine {
    var pts: [Int: [Int: [AdaptiveEffects.Point]]] = [0: [:]]
    for (k, pr) in pairs.enumerated() { pts[0]![k] = [AdaptiveEffects.Point(position: pr.0, zone: zone), AdaptiveEffects.Point(position: pr.1, zone: zone)] }
    pts[0]![pairs.count] = [AdaptiveEffects.Point(position: SIMD3(0, 0.8, -0.9), zone: zone)]   // indirizzo con una sola copia
    return AdaptiveEffects.Engine(addressCounts: [pairs.count + 2], points: pts)
}
let mirrorPairs = (0..<16).map { k -> (SIMD3<Double>, SIMD3<Double>) in
    let x = -1.8 + Double(k) * 0.22, y = 0.4 + 0.05 * Double(k % 5)
    return (SIMD3(x, y, -0.85), SIMD3(x, y, 0.85))
}
let mirrorEng = ayEngine(mirrorPairs)
var mirrorAll100 = true, classicSame = true
for p in AdaptiveEffects.presets {
    let a = AdaptiveY.analyze(mirrorEng, p, frames: 6)
    if a.score != 100 || a.twins != 16 { mirrorAll100 = false }
    let shared = AdaptiveY.frame(mirrorEng, p, elapsed: 1.3, strategy: { a.strategy($0) })
    if shared != mirrorEng.frame(p, elapsed: 1.3) { classicSame = false }
}
check(mirrorAll100, "Adaptive Y: gemelli speculari = 100/100 su tutti i 60 preset")
check(classicSame, "Adaptive Y: con gemelli speculari il risultato coincide con la regola classica (compatibilità)")

var lcg: UInt64 = 42
func ayRand() -> Double { lcg = lcg &* 6364136223846793005 &+ 1442695040888963407; return Double(lcg >> 11) / Double(1 << 53) }
let serpPairs = (0..<40).map { _ -> (SIMD3<Double>, SIMD3<Double>) in
    (SIMD3(-1.9 + 3.8 * ayRand(), 0.35 + 1.0 * ayRand(), -0.9 + 1.8 * ayRand()), SIMD3(-1.9 + 3.8 * ayRand(), 0.35 + 1.0 * ayRand(), -0.9 + 1.8 * ayRand()))
}
let serpEng = ayEngine(serpPairs)
var argminOK = true, rangeOK = true, someConflict = false, beatsClassic = true
for p in AdaptiveEffects.presets.prefix(20) {
    let a = AdaptiveY.analyze(serpEng, p, frames: 8)
    if a.residual > (a.strategyErrors.min() ?? 0) + 1e-9 { argminOK = false }
    if !(0...100).contains(a.score) || !(0...100).contains(a.classicScore) { rangeOK = false }
    if a.score < 100 { someConflict = true }
    if a.score < a.classicScore { beatsClassic = false }
    if a.plan[40] != -1 || a.plan.count != 42 { rangeOK = false }
}
check(argminOK, "Adaptive Y: la scelta per indirizzo non è mai peggio di una strategia unica")
check(rangeOK && someConflict, "Adaptive Y: punteggi 0–100, copia unica senza piano, conflitti rilevati sulla serpentina")
check(beatsClassic, "Adaptive Y: mai peggio della regola classica")

// Ottimizzazione: copie alla stessa altezza ma agli estremi opposti dell'auto; lo Scanner va lungo la
// lunghezza (conflitto massimo). Ruotare l'onda in verticale le mette in fase.
let scanPairs = (0..<12).map { k -> (SIMD3<Double>, SIMD3<Double>) in
    let y = 0.4 + 0.08 * Double(k)
    return (SIMD3(-1.5, y, -0.8), SIMD3(1.5, y, 0.6))
}
let scanEng = ayEngine(scanPairs)
let scanRep = AdaptiveY.report(scanEng, AdaptiveEffects.preset("ice_scan")!)
if let v = scanRep.variant {
    check(v.score >= scanRep.original.score + AdaptiveY.variantMinGain && abs(v.params.angle) >= Double.pi / 3,
          "Adaptive Y: variante ottimizzata (direzione ruotata) per il preset incompatibile",
          "\(scanRep.original.score) → \(v.score), \(v.params.summary)")
} else { check(false, "Adaptive Y: variante attesa", "punteggio \(scanRep.original.score)") }
let scanPlan = scanRep.best
let realFrame = AdaptiveY.frame(scanEng, AdaptiveEffects.preset("ice_scan")!, elapsed: 0.7, params: scanPlan.params, strategy: { scanPlan.strategy($0) })
check(realFrame.count == 1 && realFrame[0].count == 14 && realFrame[0][13] == .black, "Adaptive Y: un RGB per indirizzo, indirizzo vuoto spento")
let ayData = try? JSONEncoder().encode(scanRep)
check(ayData.flatMap { try? JSONDecoder().decode(AdaptiveY.PresetReport.self, from: $0) } == scanRep, "Adaptive Y: rapporto salvabile e rileggibile")
check(AdaptiveY.fingerprint(serpEng) == AdaptiveY.fingerprint(ayEngine(serpPairs)) && AdaptiveY.fingerprint(serpEng) != AdaptiveY.fingerprint(mirrorEng),
      "Adaptive Y: impronta della mappa stabile")

// MARK: Controllo gemelli
let tsA = ControllerConfig(name: "A", bleName: "", ledCount: 10, order: 0)
var tsLEDs: [PhysicalLED] = []
for k in 0..<4 { tsLEDs.append(PhysicalLED(key: LEDKey(controller: tsA.id, pixel: k), world: SIMD3(Double(k) * 0.1, 0.8, -0.8), confidence: 1, views: 1, part: "fiancata_anteriore")) }
tsLEDs.append(PhysicalLED(key: LEDKey(controller: tsA.id, pixel: 0), world: SIMD3(0, 0.8, 0.8), confidence: 1, views: 1, part: "fiancata_anteriore"))
tsLEDs.append(PhysicalLED(key: LEDKey(controller: tsA.id, pixel: 1), world: SIMD3(1.5, 1.35, -0.2), confidence: 1, views: 1, part: "tetto"))
let tStats = TwinStats.compute(CarMap(name: "t", leds: tsLEDs), design: nil)
check(tStats.addresses == 4 && tStats.twins == 2 && tStats.singles == 2 && tStats.farApart == 2 && tStats.differentZones == 1 && abs(tStats.maxDistance - simd_distance(SIMD3(0.1, 0.8, -0.8), SIMD3(1.5, 1.35, -0.2))) < 1e-9,
      "gemelli: conteggi e distanze reali senza ipotesi di simmetria")

// MARK: Auto montata a metà (3.2)
let halfCtrls = (0..<4).map { ControllerConfig(name: "Pacco \(controllerLetter($0))", bleName: "x\($0)", ledCount: 200, order: $0) }
let halfBook = Codebook(controllers: halfCtrls, only: [halfCtrls[1].id, halfCtrls[2].id])
check(halfBook.entries.map { $0.controller } == [halfCtrls[1].id, halfCtrls[2].id] && halfBook.total == 400 && halfBook.plan.frames.count == 20,
      "metà auto: scansione solo con le centraline collegate (B e C, 20 fotogrammi)")
if let glbData = FileManager.default.contents(atPath: "Resources/Audi_A1_LED1600.glb"),
   let layData = FileManager.default.contents(atPath: "Resources/Audi_A1_LED1600.json"),
   let model = try? GLTFModel.load(glbData, skipNode: { $0.hasPrefix("LED_") }),
   let lay = try? LEDLayoutImport.parse(layData) {
    let exterior = model.parts.filter { p in
        guard let m = p.material, model.materials.indices.contains(m) else { return true }
        let n = model.materials[m].name.lowercased()
        return !n.contains("interior") && !n.contains("undercarrier")
    }
    let grid = SurfaceFit.Surface(SurfaceFit.sample(triangles: exterior.map { ($0.positions, $0.indices) }))
    // Metà anteriore montata (B: cofano e paraurti; C: fiancata anteriore e montante), scansione ruotata e spostata
    // nel mondo AR, più una striscia arrotolata per terra lontano dall'auto.
    let front = lay.points.filter { $0.controller == 1 || $0.controller == 2 }.map { $0.position }
    let truth = CarAlignment(yaw: 2.1, offset: SIMD3(3.0, -0.9, 5.0), scale: 1)
    func toWorld(_ car: SIMD3<Double>) -> SIMD3<Double> {
        let c = cos(truth.yaw), s = sin(truth.yaw)
        return SIMD3(c * car.x - s * car.z, car.y, s * car.x + c * car.z) + truth.offset
    }
    check(simd_distance(truth.toCar(toWorld(SIMD3(1, 0.5, -0.3))), SIMD3(1, 0.5, -0.3)) < 1e-9, "metà auto: trasformazione di prova")
    var scanW = front.map(toWorld)
    let rolled = (0..<15).map { i in toWorld(SIMD3(2.8 + 0.03 * Double(i), 0.02, 1.6)) }
    scanW += rolled
    let t0 = Date()
    if let fit = SurfaceFit.fit(scan: scanW, surface: grid) {
        let err = front.indices.map { simd_distance(fit.alignment.toCar(scanW[$0]), front[$0]) }.max() ?? 1
        let flagged = Set(fit.outliers).intersection(Set(front.count..<scanW.count)).count
        check(err < 0.04 && fit.isGood, "metà auto: allineata alla carrozzeria senza usare il progetto",
              String(format: "errore max %.1f cm · %@ · %.1f s", err * 100, fit.summary, Date().timeIntervalSince(t0)))
        check(flagged >= 14 && fit.outliers.count <= flagged + 20, "metà auto: punti fuori dalla carrozzeria segnalati", "\(flagged)/15, totali \(fit.outliers.count)")
    } else { check(false, "metà auto: allineamento") }
    // Seconda posa (come l'autotest nell'app): con il progetto come riferimento debole la fiancata
    // non può scivolare o girarsi di 180° pur restando "sulla carrozzeria".
    do {
        let pose = CarAlignment(yaw: 2.4, offset: SIMD3(1.7, -1.1, -2.3), scale: 1)
        func w2(_ p: SIMD3<Double>) -> SIMD3<Double> {
            let c = cos(pose.yaw), s = sin(pose.yaw)
            return SIMD3(c * p.x - s * p.z, p.y, s * p.x + c * p.z) + pose.offset
        }
        let frontPts = lay.points.filter { $0.controller == 1 || $0.controller == 2 }
        let keys = frontPts.map { LEDKey(controller: halfCtrls[$0.controller].id, pixel: $0.pixel) }
            + (0..<12).map { LEDKey(controller: halfCtrls[2].id, pixel: 199 - $0) }
        let scan2 = frontPts.map { w2($0.position) } + (0..<12).map { w2(SIMD3(2.9 + 0.03 * Double($0), 0.02, 1.7)) }
        let design = lay.points.compactMap { p -> EffectPoint? in
            halfCtrls.indices.contains(p.controller) ? EffectPoint(key: LEDKey(controller: halfCtrls[p.controller].id, pixel: p.pixel), position: p.position) : nil
        }
        let prior = SurfaceFit.designPrior(keys: keys, design: design)
        let t1 = Date()
        if let f2 = SurfaceFit.fit(scan: scan2, surface: grid, prior: prior) {
            let err = frontPts.indices.map { simd_distance(f2.alignment.toCar(scan2[$0]), frontPts[$0].position) }.max() ?? 1
            check(err < 0.04 && f2.isGood && f2.outliers.count >= 12, "metà auto: seconda posa con il progetto come riferimento",
                  String(format: "errore max %.1f cm · %@ · %.1f s", err * 100, f2.summary, Date().timeIntervalSince(t1)))
        } else { check(false, "metà auto: seconda posa") }
        // Montaggio spostato di 12 cm rispetto al progetto: deve vincere comunque la carrozzeria.
        let shifted = design.map { EffectPoint(key: $0.key, position: $0.position + SIMD3(0.12, 0, 0)) }
        if let f3 = SurfaceFit.fit(scan: scan2, surface: grid, prior: SurfaceFit.designPrior(keys: keys, design: shifted)) {
            let err = frontPts.indices.map { simd_distance(f3.alignment.toCar(scan2[$0]), frontPts[$0].position) }.max() ?? 1
            check(err < 0.05 && f3.isGood, "metà auto: progetto impreciso non tira fuori dalla carrozzeria", String(format: "errore max %.1f cm", err * 100))
        } else { check(false, "metà auto: progetto impreciso") }
    }
    // Scansione reale: rumore di profondità, LED 1,5 cm sopra la carrozzeria, 10% di codici sbagliati sparsi
    // fino a 4 m e 15% di riflessi specchiati sotto il pavimento (garage lucido). Prima finiva a 2 m dall'auto.
    do {
        var rr = LCG(s: 7)
        func gauss() -> Double { Double(rr.next() + rr.next() + rr.next() + rr.next() - 2) * 1.73 }
        let real = lay.points.filter { $0.controller == 0 || $0.controller == 2 }.map { $0.position }
        var car = real.map { $0 + SIMD3(0.015 * gauss(), 0.015 + 0.015 * gauss(), 0.015 * gauss()) }
        for i in 0..<(real.count / 10) {
            let p = real[(i * 37) % real.count]
            car.append(p + SIMD3(Double(rr.next() * 8 - 4), Double(rr.next() * 2.4 - 1.2), Double(rr.next() * 8 - 4)))
        }
        for i in 0..<(real.count * 15 / 100) { let p = real[(i * 53 + 5) % real.count]; car.append(SIMD3(p.x, -p.y, p.z)) }
        let pose = CarAlignment(yaw: 2.4, offset: SIMD3(1.7, -1.1, -2.3), scale: 1)
        func w3(_ p: SIMD3<Double>) -> SIMD3<Double> {
            let c = cos(pose.yaw), s = sin(pose.yaw)
            return SIMD3(c * p.x - s * p.z, p.y, s * p.x + c * p.z) + pose.offset
        }
        let scanR = car.map(w3)
        let t2 = Date()
        if let f = SurfaceFit.fit(scan: scanR, surface: grid) {
            let errs = real.indices.map { simd_distance(f.alignment.toCar(scanR[$0]), real[$0]) }.sorted()
            let medErr = errs[errs.count / 2]
            check(medErr < 0.06 && f.isGood, "scansione reale: riflessi e codici sbagliati non spostano l'allineamento",
                  String(format: "errore mediano %.1f cm · %@ · %.1f s", medErr * 100, f.summary, Date().timeIntervalSince(t2)))
            let auto = AutoAlign.fit(scanR)
            let cFit = SurfaceFit.surfaceCost(scanR.map { f.alignment.toCar($0) }, grid)
            let cAuto = SurfaceFit.surfaceCost(scanR.map { auto.toCar($0) }, grid)
            check(cFit < cAuto, "scansione reale: si sceglie l'allineamento che sta sulla carrozzeria", String(format: "carrozzeria %.1f cm, per forma %.1f cm", cFit * 100, cAuto * 100))
        } else { check(false, "scansione reale: allineamento") }
    }
    // Solo il cofano: superficie quasi piatta, deve comunque finire sul cofano e non sul tetto.
    let hood = lay.points.filter { $0.zone == "cofano" }.map { $0.position }
    if let fitHood = SurfaceFit.fit(scan: hood.map(toWorld), surface: grid) {
        let err = hood.indices.map { simd_distance(fitHood.alignment.toCar(toWorld(hood[$0])), hood[$0]) }.max() ?? 1
        check(err < 0.05, "metà auto: il solo cofano resta sul cofano", String(format: "errore max %.1f cm", err * 100))
    } else { check(false, "metà auto: cofano") }
    // Copertura della mappa parziale e parti mancanti dal progetto.
    let halfLEDs = lay.points.filter { $0.controller == 1 || $0.controller == 2 }.map {
        PhysicalLED(key: LEDKey(controller: halfCtrls[$0.controller].id, pixel: $0.pixel), world: $0.position, confidence: 1, views: 1)
    }
    let halfMap = CarMap(name: "Metà", leds: halfLEDs)
    let cov = MapCoverage.compute(halfMap, controllers: halfCtrls, design: lay.points)
    check(cov.mappedAddresses == 400 && cov.totalAddresses == 800 && cov.controllers.map { $0.mapped } == [0, 200, 200, 0]
          && cov.zones[.cofano]?.mapped == cov.zones[.cofano]?.expected && cov.zones[.tetto]?.mapped == 0,
          "metà auto: copertura per centralina e per zona")
    check(MapCoverage.missingDesignPoints(halfMap, controllers: halfCtrls, design: lay.points).count == 800, "metà auto: punti di progetto ancora da mappare")
}

// MARK: Mappatura multi-vista come le Twinkly (3.6)
check(ViewPosition(name: "Lato destro") == .right && ViewPosition(name: "boh") == .unknown && ViewPosition.right.bearing == .pi / 2,
      "multi-vista: posizioni delle viste")
if let glbData = FileManager.default.contents(atPath: "Resources/Audi_A1_LED1600.glb"),
   let layData = FileManager.default.contents(atPath: "Resources/Audi_A1_LED1600.json"),
   let model = try? GLTFModel.load(glbData, skipNode: { $0.hasPrefix("LED_") }),
   let lay = try? LEDLayoutImport.parse(layData) {
    let body = model.parts.filter { p in
        guard let m = p.material, model.materials.indices.contains(m) else { return true }
        return SurfaceFit.isLEDSurface(material: model.materials[m].name)
    }
    let samples = SurfaceFit.sample(triangles: body.map { ($0.positions, $0.indices) })
    let surf = SurfaceFit.Surface(samples)
    let occ = SurfaceFit.Occupancy(samples)
    let ctrls = (0..<4).map { ControllerConfig(name: "P\($0)", bleName: "m\($0)", ledCount: 200, order: $0) }
    // LED veri: punti di progetto di due centraline appoggiati sulla carrozzeria (come montati).
    var truth: [(LEDKey, SIMD3<Double>)] = []
    for p in lay.points where p.controller == 1 || p.controller == 2 {
        if let q = surf.fine.nearest(p.position, maxDistance: 0.06)?.point { truth.append((LEDKey(controller: ctrls[p.controller].id, pixel: p.pixel), q)) }
    }
    var rr = SplitMix(seed: 99)
    func u() -> Double { Double(rr.next() % 1_000_000) / 1_000_000 }
    func gauss() -> Double { (u() + u() + u() + u() - 2) * 1.73 }
    let positions: [ViewPosition] = [.front, .frontRight, .right, .rearRight, .rear, .rearLeft, .left, .frontLeft]
    var obs: [LEDObservation] = []
    var seen = Set<Int>()
    var hints: [Int: ViewPosition] = [:]
    let basePhi = 2.4, baseT = SIMD3<Double>(1.7, -1.1, -2.3)
    for (v, pos) in positions.enumerated() {
        let b = pos.bearing!
        let cam = SIMD3<Double>(3.6 * cos(b), 1.5, 3.6 * sin(b))
        let fwd = simd_normalize(SIMD3<Double>(0, 0.6, 0) - cam)
        // Ogni vista ha il suo "salto" di tracciamento AR (molto peggio del reale): rotazione e spostamento propri.
        let phi = basePhi + (u() - 0.5) * 0.3
        let tv = baseT + SIMD3(u() - 0.5, (u() - 0.5) * 0.1, u() - 0.5) * 2.4
        func w(_ p: SIMD3<Double>) -> SIMD3<Double> { SurfaceFit.rot(phi, p) + tv }
        hints[v] = pos
        for (i, (k, p)) in truth.enumerated() {
            let d = simd_normalize(p - cam)
            guard simd_dot(d, fwd) > cos(0.6) else { continue }
            // Visibile solo se il primo punto colpito è il LED stesso.
            guard let h = SurfaceFit.cast(origin: cam, direction: d, occupancy: occ, surface: surf), simd_distance(h, p) < 0.05 else { continue }
            seen.insert(i)
            let nd = simd_normalize(d + SIMD3(gauss(), gauss(), gauss()) * 0.003)
            let dist = simd_distance(p, cam) + gauss() * 0.015 + (u() < 0.1 ? 0.3 : 0)
            obs.append(LEDObservation(key: k, view: v, point: w(cam + nd * dist), ray: Ray(origin: w(cam), direction: SurfaceFit.rot(phi, nd)), weight: 1))
        }
    }
    let t0 = Date()
    if let res = MultiViewMapper.map(obs, positions: hints, surface: surf, occupancy: occ, copies: [:]) {
        var errs: [Double] = []
        for i in seen {
            let (k, p) = truth[i]
            let d = res.leds.filter { $0.key == k }.map { simd_distance($0.world, p) }.min() ?? 9
            errs.append(d)
        }
        errs.sort()
        let med = errs[errs.count / 2], found = errs.filter { $0 < 0.05 }.count
        let linked = res.links.filter { $0.linked }.count
        check(linked == positions.count && med < 0.03 && Double(found) >= 0.9 * Double(seen.count),
              "multi-vista: 8 viste con tracciamento AR saltato, LED al posto giusto",
              String(format: "%d/%d viste agganciate · errore mediano %.1f cm · %d/%d LED entro 5 cm · %.1f s", linked, positions.count, med * 100, found, seen.count, Date().timeIntervalSince(t0)))
        check(res.leds.allSatisfy { (surf.fine.nearest($0.world, maxDistance: 0.05)) != nil }, "multi-vista: tutti i LED sulla carrozzeria, nessuno sui vetri", res.summary)
    } else { check(false, "multi-vista: mappatura") }
    // Mappa di riferimento (es. quella sistemata): imprecisa di qualche cm, con il 15% di LED messi a caso
    // (come il tetto stimato). Senza indicare da dove sono le viste, la nuova mappa va al posto giusto.
    var refMap: [LEDKey: [SIMD3<Double>]] = [:]
    for (i, (k, p)) in truth.enumerated() {
        let q = i % 7 == 0 ? SIMD3(u() * 3 - 1.5, 1.4, u() - 0.5) : p + SIMD3(0.06, 0, 0.04) + SIMD3(gauss(), gauss(), gauss()) * 0.02
        refMap[k, default: []].append(q)
    }
    let t1 = Date()
    if let res = MultiViewMapper.map(obs, positions: [:], surface: surf, occupancy: occ, copies: [:], reference: refMap) {
        var errs: [Double] = []
        for i in seen {
            let (k, p) = truth[i]
            errs.append(res.leds.filter { $0.key == k }.map { simd_distance($0.world, p) }.min() ?? 9)
        }
        errs.sort()
        // Il riferimento è spostato di 7 cm lungo la fiancata: la nuova mappa non può fare meglio di lui lungo
        // le superfici lisce, ma non deve sbagliare di più (niente lati scambiati o scivolamenti).
        let med = errs[errs.count / 2], found = errs.filter { $0 < 0.10 }.count
        check(res.referenceMatches > 0 && med < 0.09 && Double(found) >= 0.85 * Double(seen.count),
              "multi-vista: appoggio sulla mappa di riferimento (senza posizioni delle viste)",
              String(format: "%d LED di riferimento · errore mediano %.1f cm (riferimento spostato di 7 cm) · %d/%d entro 10 cm · %.1f s", res.referenceMatches, med * 100, found, seen.count, Date().timeIntervalSince(t1)))
    } else { check(false, "multi-vista: appoggio sulla mappa di riferimento") }
    // Riferimento di altre centraline (nessun numero in comune): si torna all'appoggio per forma.
    let otherRef = [LEDKey(controller: UUID(), pixel: 1): [SIMD3<Double>(0, 1, 0)]]
    let fb = MultiViewMapper.map(obs, positions: hints, surface: surf, occupancy: occ, copies: [:], reference: otherRef)
    check(fb != nil && fb?.referenceMatches == 0, "multi-vista: riferimento senza LED in comune ignorato")
    // Con una mappa di riferimento (imprecisa: rumore 2 cm, spostata di 4 cm, 10% di punti sbagliati di 30 cm),
    // senza indicare da dove sono le viste: ogni vista si aggancia per numero di LED.
    var ref: [LEDKey: [SIMD3<Double>]] = [:]
    for (i, (k, p)) in truth.enumerated() {
        var q = p + SIMD3(gauss(), gauss(), gauss()) * 0.02 + SIMD3(0.04, 0, 0)
        if i % 10 == 3 { q += SIMD3(0.3, 0, -0.2) }
        ref[k, default: []].append(q)
    }
    let t2r = Date()
    if let res = MultiViewMapper.map(obs, positions: [:], surface: surf, occupancy: occ, copies: [:], reference: ref) {
        var errs: [Double] = []
        for i in seen {
            let (k, p) = truth[i]
            errs.append(res.leds.filter { $0.key == k }.map { simd_distance($0.world, p) }.min() ?? 9)
        }
        errs.sort()
        let med = errs[errs.count / 2], found = errs.filter { $0 < 0.06 }.count
        let linked = res.links.filter { $0.linked }.count
        check(res.referenceMatches > 0 && linked == positions.count && med < 0.045 && Double(found) >= 0.9 * Double(seen.count),
              "multi-vista: con mappa di riferimento imprecisa, senza posizioni delle viste",
              String(format: "%d/%d agganciate · errore mediano %.1f cm · %d/%d entro 6 cm · %.1f s", linked, positions.count, med * 100, found, seen.count, Date().timeIntervalSince(t2r)))
    } else { check(false, "multi-vista: con mappa di riferimento") }
    // Vista "dall'alto" sul tetto: i suoi LED non sono nella mappa di riferimento, ma stesso tracciamento AR
    // delle altre viste: viene messa con la loro correzione e tenuta perché i punti stanno sulla carrozzeria.
    do {
        let roofKeys = (0..<30).map { LEDKey(controller: ctrls[3].id, pixel: $0) }
        var roofObs: [LEDObservation] = []
        // Stesso salto AR per tutte le viste (realistico: una sola sessione).
        let phi = 2.4, tv = SIMD3<Double>(1.7, -1.1, -2.3)
        func w(_ p: SIMD3<Double>) -> SIMD3<Double> { SurfaceFit.rot(phi, p) + tv }
        var sameSession: [LEDObservation] = []
        for o in obs where o.view < 3 {
            // ricostruisce le osservazioni delle prime 3 viste con un unico salto AR
            sameSession.append(o)
        }
        let cam = SIMD3<Double>(0, 2.6, 1.2)
        for (i, k) in roofKeys.enumerated() {
            let x = -0.9 + Double(i % 10) * 0.12, z = 0.15 + Double(i / 10) * 0.15
            guard let top = surf.fine.nearest(SIMD3(x, 1.45, z), maxDistance: 0.2)?.point else { continue }
            let d = simd_normalize(top - cam)
            roofObs.append(LEDObservation(key: k, view: 50, point: w(top), ray: Ray(origin: w(cam), direction: SurfaceFit.rot(phi, d)), weight: 1))
        }
        // Le viste "vere" con lo stesso salto AR: si generano dai LED veri.
        var base: [LEDObservation] = []
        for (v, pos) in [ViewPosition.right, .frontRight, .rearRight].enumerated() {
            let b = pos.bearing!
            let c = SIMD3<Double>(3.6 * cos(b), 1.5, 3.6 * sin(b))
            for (k, p) in truth where simd_dot(simd_normalize(p - c), simd_normalize(SIMD3(0, 0.6, 0) - c)) > cos(0.6) {
                guard let h = SurfaceFit.cast(origin: c, direction: simd_normalize(p - c), occupancy: occ, surface: surf), simd_distance(h, p) < 0.05 else { continue }
                base.append(LEDObservation(key: k, view: 60 + v, point: w(p), ray: Ray(origin: w(c), direction: SurfaceFit.rot(phi, simd_normalize(p - c))), weight: 1))
            }
        }
        if let res = MultiViewMapper.map(base + roofObs, positions: [:], surface: surf, occupancy: occ, copies: [:], reference: ref) {
            let roofLeds = res.leds.filter { $0.key.controller == ctrls[3].id }
            let link = res.links.first { $0.view == 50 }
            check(link?.linked == true && link?.byTracking == true && roofLeds.count >= 25 && roofLeds.allSatisfy { $0.world.y > 1.2 },
                  "multi-vista: tetto visto solo dall'alto tenuto grazie al tracciamento", "\(roofLeds.count) LED sul tetto · \(link?.note ?? "-")")
        } else { check(false, "multi-vista: tetto dall'alto") }
        _ = sameSession
    }
    // Con il riferimento, una vista che non vede LED noti resta fuori (non sporca la mappa) e lo dice.
    let strangers = obs.filter { $0.view == 2 }.map { o -> LEDObservation in var c = o; c.view = 77; c.key = LEDKey(controller: UUID(), pixel: o.key.pixel); return c }
    let regRef = MultiViewMapper.register(obs + strangers, seed: ref)
    check(regRef.poses[77] == nil && regRef.links.first { $0.view == 77 }?.note.contains("mappa di riferimento") == true
          && regRef.links.filter { $0.view != 77 }.allSatisfy { $0.linked },
          "multi-vista: vista senza LED noti esclusa e segnalata")
    // Una vista senza LED in comune non si aggancia e lo dice.
    let lone = obs.filter { $0.view == 0 }.prefix(5).map { o -> LEDObservation in var c = o; c.view = 42; c.key = LEDKey(controller: UUID(), pixel: 0); return c }
    let reg = MultiViewMapper.register(obs + lone)
    check(reg.links.first { $0.view == 42 }?.linked == false && reg.links.first { $0.view == 42 }?.note.contains("Non agganciata") == true,
          "multi-vista: vista senza LED in comune segnalata")
}

// MARK: Guida "dove mettersi" (3.7.1)
do {
    let k = { (i: Int) in LEDKey(controller: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, pixel: i) }
    // Fiancata destra (z = +0.85), cofano destro, tetto destro.
    var tg: [(LEDKey, SIMD3<Double>)] = []
    for i in 0..<60 { tg.append((k(i), SIMD3(-1.6 + Double(i) * 0.055, 0.7, 0.85))) }
    for i in 0..<20 { tg.append((k(100 + i), SIMD3(1.3 + Double(i % 5) * 0.1, 0.95, 0.1 + Double(i / 5) * 0.15))) }
    for i in 0..<15 { tg.append((k(200 + i), SIMD3(-0.8 + Double(i) * 0.08, 1.42, 0.3))) }
    let first = ScanGuide.next(targets: tg, seen: [], done: [])
    check(first?.position == .right, "guida: la prima vista consigliata è il lato con più LED", "\(first?.position.label ?? "-")")
    let seenSide = Set((0..<60).map(k))
    let second = ScanGuide.next(targets: tg, seen: seenSide, done: [.right])
    check(second != nil && second!.position != .right && second!.position != .left && second!.toSee > 0,
          "guida: dopo la fiancata consiglia un'altra parte con LED da vedere", "\(second?.position.label ?? "-") · \(second?.toSee ?? 0) da vedere · \(second?.known ?? 0) già visti")
    let all = Set(tg.map { $0.0 })
    check(ScanGuide.next(targets: tg, seen: all, done: [.right, .front, .top]) == nil, "guida: niente da consigliare quando tutto è visto")
    check(ScanGuide.faces(SIMD3(0, 1.42, 0.3), .top) && !ScanGuide.faces(SIMD3(0, 0.7, 0.85), .left) && ScanGuide.faces(SIMD3(0, 0.7, 0.85), .right),
          "guida: tetto dall'alto, fiancata destra non da sinistra")
}

// MARK: Live a budget (3.7.2)
do {
    let n = 200
    let cur = [RGB](repeating: .black, count: n)
    let tgt = (0..<n).map { RGB(r: UInt8($0), g: UInt8(255 - $0), b: 40) }   // ogni LED diverso: 201 comandi pieni
    let full = PixelPlanner.plan(current: cur, target: tgt)
    let b = PixelPlanner.budgeted(current: cur, target: tgt, budget: 30)
    var canvas = cur
    var frames = 0
    func err(_ a: [RGB]) -> Int { zip(a, tgt).reduce(0) { $0 + abs(Int($1.0.r) - Int($1.1.r)) + abs(Int($1.0.g) - Int($1.1.g)) + abs(Int($1.0.b) - Int($1.1.b)) } }
    let e0 = err(canvas)
    while frames < 20 {
        let ops = PixelPlanner.budgeted(current: canvas, target: tgt, budget: 30)
        if ops.isEmpty { break }
        for o in ops { PixelPlanner.apply(o, to: &canvas) }
        frames += 1
    }
    check(full.count > 150 && b.count <= 30 && canvas == tgt && frames <= 8,
          "live a budget: massimo 30 comandi per fotogramma, l'immagine arriva esatta in pochi fotogrammi",
          "\(full.count) comandi pieni → \(b.count) per fotogramma, esatta dopo \(frames) fotogrammi")
    var c2 = cur
    for o in b { PixelPlanner.apply(o, to: &c2) }
    check(err(c2) < e0 / 2, "live a budget: il primo fotogramma toglie più di metà dell'errore", "errore \(e0) → \(err(c2))")
    check(PixelPlanner.budgeted(current: cur, target: [RGB](repeating: .red, count: n), budget: 30) == [.fill(.red)], "live a budget: colore unico = un solo riempimento")
}

print("\n\(passed) superati, \(failures) falliti")
if let dir = CommandLine.arguments.dropFirst().first {
    try? "\(passed) superati, \(failures) falliti\n".write(toFile: dir + "/logic-summary.txt", atomically: true, encoding: .utf8)
}
exit(failures == 0 ? 0 : 1)

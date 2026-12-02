import AVFoundation

/// Tiene viva l'app con lo schermo bloccato mentre gli effetti vengono inviati all'auto.
/// iOS sospende le app in background: con un audio silenzioso in riproduzione (mescolato agli altri,
/// non interrompe la musica) il ciclo di invio Bluetooth continua anche a telefono bloccato.
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()
    static let settingKey = "keepAliveLocked"

    /// Attivo di default: si può spegnere in Impostazioni.
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: settingKey) }
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var configured = false
    private(set) var isRunning = false
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard Self.enabled, !isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if !configured {
                engine.attach(player)
                let format = engine.mainMixerNode.outputFormat(forBus: 0)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                configured = true
            }
            let format = engine.mainMixerNode.outputFormat(forBus: 0)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(format.sampleRate, 8000))) else { return }
            buffer.frameLength = buffer.frameCapacity   // tutto zero: silenzio
            if !engine.isRunning { try engine.start() }
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            isRunning = true
            observeInterruptions()
        } catch {
            isRunning = false
        }
    }

    func stop() {
        guard isRunning else { return }
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isRunning = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    /// Dopo una telefonata o un altro audio che interrompe, si riparte da soli.
    private func observeInterruptions() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, self.isRunning,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self.isRunning = false
            self.observers.forEach(nc.removeObserver)
            self.observers = []
            self.start()
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.isRunning = false
            self.configured = false
            self.start()
        })
    }
}

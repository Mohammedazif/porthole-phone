import AVFoundation
import Foundation

/// Maintains the paired companion link while Porthole is in the background.
/// The audio session mixes with the current route and always outputs silence.
final class CompanionBackgroundAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let buffer: AVAudioPCMBuffer
    private var observers: [NSObjectProtocol] = []
    private(set) var requested = false
    private var starting = false
    private var interrupted = false
    private var sessionActive = false
    var running: Bool { sessionActive && engine.isRunning && player.isPlaying }

    init?() {
        let frames: AVAudioFrameCount = 8_000
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = frames
        for index in 0..<Int(frames) { samples[index] = 0 }
        self.buffer = buffer

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        // The samples are zeros, so it's silent at full volume. At volume 0
        // the engine may send nothing to the output, and iOS can then take
        // Porthole for an app that isn't playing and pause it.
        engine.mainMixerNode.outputVolume = 1

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: .main) { [weak self] _ in self?.restartIfNeeded() })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: .main) { [weak self] _ in self?.restartIfNeeded() })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in self?.audioInterrupted(note) })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        stopPlayback()
    }

    func setRequested(_ value: Bool) {
        guard requested != value else { return }
        requested = value
        if value {
            restartIfNeeded()
        } else {
            interrupted = false
            stopPlayback()
        }
    }

    private func restartIfNeeded() {
        guard requested, !starting, !interrupted, (!sessionActive || !engine.isRunning || !player.isPlaying) else { return }
        starting = true
        defer { starting = false }
        let session = AVAudioSession.sharedInstance()
        do {
            if !sessionActive {
                try session.setCategory(.playback, options: [.mixWithOthers])
                try session.setActive(true)
                sessionActive = true
            }
            player.stop()
            if !engine.isRunning { try engine.start() }
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
        } catch {
            DiagnosticLog.note("staying connected in the background: iOS refused the silent audio (\(error.localizedDescription))")
            stopPlayback()
        }
    }

    private func audioInterrupted(_ note: Notification) {
        guard requested, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let interruption = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch interruption {
        case .began:
            var why = "another app took the audio"
            if #available(iOS 14.5, *), let raw = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt,
               let reason = AVAudioSession.InterruptionReason(rawValue: raw) {
                switch reason {
                case .appWasSuspended: why = "iOS suspended Porthole"
                case .builtInMicMuted: why = "the microphone was muted"
                default: why = "another app took the audio"
                }
            }
            DiagnosticLog.note("staying connected in the background: \(why); iOS may pause Porthole")
            interrupted = true
            sessionActive = false
            player.stop()
            engine.stop()
        case .ended:
            DiagnosticLog.note("staying connected in the background: audio back")
            interrupted = false
            restartIfNeeded()
        @unknown default:
            break
        }
    }

    private func stopPlayback() {
        let session = AVAudioSession.sharedInstance()
        let usingAirPlay = sessionActive && session.currentRoute.outputs.contains { $0.portType == .airPlay }
        player.stop()
        engine.stop()
        if sessionActive {
            sessionActive = false
            // Leave the selected AirPlay route in place when stopping the silent player.
            if !usingAirPlay {
                try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            }
        }
    }
}

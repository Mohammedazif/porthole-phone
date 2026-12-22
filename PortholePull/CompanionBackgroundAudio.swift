import AVFoundation
import UIKit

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
    /// The next try to take the audio back while it's interrupted.
    private var nextTry: DispatchWorkItem?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var interruptedAt = Date.distantPast
    /// Interruptions in quick succession, each soon after the audio was taken back.
    private var repeats = 0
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
        stopTrying()
        stopPlayback()
    }

    func setRequested(_ value: Bool) {
        guard requested != value else { return }
        requested = value
        if value {
            restartIfNeeded()
        } else {
            interrupted = false
            repeats = 0
            stopTrying()
            stopPlayback()
        }
    }

    private func restartIfNeeded() {
        guard requested, !starting, !interrupted, (!sessionActive || !engine.isRunning || !player.isPlaying) else { return }
        do {
            try startPlayback()
        } catch {
            DiagnosticLog.note("staying connected in the background: iOS refused the silent audio (\(error.localizedDescription))")
            stopPlayback()
        }
    }

    private func startPlayback() throws {
        starting = true
        defer { starting = false }
        let session = AVAudioSession.sharedInstance()
        if !sessionActive {
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            sessionActive = true
        }
        player.stop()
        if !engine.isRunning { try engine.start() }
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.play()
    }

    /// iOS doesn't always say when an interruption is over, and without audio it
    /// pauses Porthole within seconds: the PC then gets no answer until Porthole is
    /// opened. Background time keeps Porthole running for a while longer, and it asks
    /// for the audio itself. The session mixes, so nothing is taken from another app.
    private func takeAudioBack() {
        stopTrying()
        repeats = Date().timeIntervalSince(interruptedAt) < 60 ? min(repeats + 1, 4) : 0
        interruptedAt = Date()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Stay connected") { [weak self] in
            guard let self else { return }
            DiagnosticLog.note("staying connected in the background: the audio stayed taken; iOS pauses Porthole until it's opened")
            self.stopTrying()
        }
        // Taken again right after it was back: wait longer each time.
        tryAgain(after: 0.5 * Double(1 << repeats), tries: 1)
    }

    private func tryAgain(after delay: TimeInterval, tries: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.requested, self.interrupted, !self.starting else { return }
            do {
                try self.startPlayback()
                self.interrupted = false
                DiagnosticLog.note("staying connected in the background: took the audio back at try \(tries)")
                self.stopTrying()
            } catch {
                self.releaseFailedStart()
                self.tryAgain(after: 1, tries: tries + 1)
            }
        }
        nextTry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The session may be active although the engine didn't start.
    private func releaseFailedStart() {
        player.stop()
        engine.stop()
        sessionActive = false
    }

    private func stopTrying() {
        nextTry?.cancel()
        nextTry = nil
        guard backgroundTask != .invalid else { return }
        let task = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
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
            takeAudioBack()
        case .ended:
            guard interrupted else { return } // already taken back
            DiagnosticLog.note("staying connected in the background: audio back")
            interrupted = false
            restartIfNeeded()
            if running {
                stopTrying()
            } else {
                interrupted = true
                nextTry?.cancel()
                tryAgain(after: 1, tries: 1)
            }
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

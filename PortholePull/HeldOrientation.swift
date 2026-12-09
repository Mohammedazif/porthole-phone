import CoreMotion
import Foundation

/// How the phone is physically held, from gravity, read the same way as the
/// broadcast does (PortholeBroadcast/SampleHandler): 1 upright, 2 upside down,
/// 3 top to the left, 4 top to the right. The PC aims the pointer on the USB
/// picture by it, since that picture comes with no turn reports. Lying flat,
/// or held at an angle between two sides, keeps the last.
final class HeldOrientation {
    private let motion = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private var candidate: (value: UInt8, count: Int) = (0, 0)  // motion queue only
    private var reported: UInt8 = 0                              // motion queue only
    private var generation = 0                                   // main thread only

    /// Starts reading. `changed` runs on the main thread with each settled
    /// value (five readings in a row, one second), the first as soon as it
    /// settles. Main thread.
    func start(changed: @escaping (UInt8) -> Void) {
        stop()
        guard motion.isDeviceMotionAvailable else { return }
        let current = generation
        motionQueue.addOperation { [weak self] in
            self?.candidate = (0, 0)
            self?.reported = 0
        }
        motion.deviceMotionUpdateInterval = 0.2
        motion.startDeviceMotionUpdates(to: motionQueue) { [weak self] data, _ in
            guard let self, let gravity = data?.gravity else { return }
            // Only a clear, settled tilt counts, as in the broadcast: the
            // screen's own axes are compared with each other, and one clearly
            // beyond the other counts.
            let x = abs(gravity.x), y = abs(gravity.y)
            let seen: UInt8
            if y > 0.45, y > 2 * x {
                seen = gravity.y < 0 ? 1 : 2
            } else if x > 0.45, x > 2 * y {
                seen = gravity.x < 0 ? 3 : 4
            } else {
                self.candidate = (0, 0)
                return
            }
            self.candidate = seen == self.candidate.value ? (seen, self.candidate.count + 1) : (seen, 1)
            guard self.candidate.count >= 5, seen != self.reported else { return }
            self.reported = seen
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current else { return }
                changed(seen)
            }
        }
    }

    /// Main thread.
    func stop() {
        generation += 1
        if motion.isDeviceMotionActive {
            motion.stopDeviceMotionUpdates()
        }
    }
}

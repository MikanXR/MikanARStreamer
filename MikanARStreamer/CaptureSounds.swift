import AudioToolbox

/// The audible confirmations a capture makes.
///
/// The phone is usually on a rig or at arm's length while a take is running, so
/// the on-screen state is not always readable. These are the stock system sounds
/// the camera and voice memo apps use, which means they already sound like what
/// they mean and they follow the ringer switch without any extra handling.
enum CaptureSounds {

    /// System sound ids from `/System/Library/Audio/UISounds`.
    enum Cue: SystemSoundID {
        case recordStart = 1117
        case recordStop = 1118
        case shutter = 1108
    }

    /// Play a cue. Safe from any thread: `AudioServicesPlaySystemSound` is
    /// asynchronous and thread safe, which is why the photo path can call it
    /// straight from ARKit's delegate thread.
    static func play(_ cue: Cue) {
        AudioServicesPlaySystemSound(cue.rawValue)
    }
}

import Foundation
import PersonalCoachLib

final class MockPermissionChecker: PermissionChecking {
    var microphoneState: PermissionState = .unknown
    var screenRecordingState: PermissionState = .unknown
    var speechRecognitionState: PermissionState = .unknown

    /// Separate async state for screen recording to simulate sync/async divergence.
    /// When non-nil, `checkScreenRecordingPermissionAsync()` returns this instead of `screenRecordingState`.
    var screenRecordingAsyncState: PermissionState?

    var microphoneRequestCount = 0
    var speechRecognitionRequestCount = 0
    var microphoneRequestResult: PermissionState = .granted
    var speechRecognitionRequestResult: PermissionState = .granted

    /// Tracks how many times the sync screen recording check was called
    var screenRecordingSyncCheckCount = 0
    /// Tracks how many times the async screen recording check was called
    var screenRecordingAsyncCheckCount = 0

    func checkMicrophonePermission() -> PermissionState { microphoneState }

    func requestMicrophonePermission() async -> PermissionState {
        microphoneRequestCount += 1
        microphoneState = microphoneRequestResult
        return microphoneRequestResult
    }

    func checkScreenRecordingPermission() -> PermissionState {
        screenRecordingSyncCheckCount += 1
        return screenRecordingState
    }

    func checkScreenRecordingPermissionAsync() async -> PermissionState {
        screenRecordingAsyncCheckCount += 1
        return screenRecordingAsyncState ?? screenRecordingState
    }

    func checkSpeechRecognitionPermission() -> PermissionState { speechRecognitionState }

    func requestSpeechRecognitionPermission() async -> PermissionState {
        speechRecognitionRequestCount += 1
        speechRecognitionState = speechRecognitionRequestResult
        return speechRecognitionRequestResult
    }
}

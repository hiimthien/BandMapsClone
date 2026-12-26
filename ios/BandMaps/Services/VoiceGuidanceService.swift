import Foundation
import AVFoundation

@MainActor
final class VoiceGuidanceService: NSObject, ObservableObject {
    @Published var isMuted: Bool = false
    @Published var isSpeaking: Bool = false

    private let synthesizer = AVSpeechSynthesizer()
    private var lastSpokenStepKey: String = ""
    private var lastOverspeedSpokenAt: Date = .distantPast
    private var audioSessionConfigured = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func prepareAudioSession() {
        guard !audioSessionConfigured else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playback,
                mode: .voicePrompt,
                options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            audioSessionConfigured = true
        } catch {
            // Silently ignore on simulator or restricted audio environments
        }
    }

    func deactivateAudioSession() {
        synthesizer.stopSpeaking(at: .immediate)
        audioSessionConfigured = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func announceRouteStart(destinationName: String, durationText: String, distanceText: String) {
        lastSpokenStepKey = ""
        speak("Bắt đầu dẫn đường đến \(destinationName). Quãng đường \(distanceText), dự kiến \(durationText).")
    }

    func announceRerouting() {
        speak("Bạn đang đi lệch hướng. Đang tính lại lộ trình.")
    }

    func announceArrival(destinationName: String) {
        let key = "arrived-\(destinationName)"
        guard lastSpokenStepKey != key else { return }
        lastSpokenStepKey = key
        speak("Bạn đã đến \(destinationName).")
    }

    func evaluateTurnAnnouncement(
        stepIndex: Int,
        maneuver: ManeuverType,
        roundaboutExit: Int? = nil,
        distanceMeters: Double,
        roadName: String
    ) {
        guard !isMuted else { return }

        if maneuver == .arrive && distanceMeters <= 25 {
            announceArrival(destinationName: roadName.isEmpty ? "điểm đến" : roadName)
            return
        }

        let bucket: Int?
        if distanceMeters <= 35 {
            bucket = 30
        } else if distanceMeters >= 85 && distanceMeters <= 125 {
            bucket = 100
        } else if distanceMeters >= 270 && distanceMeters <= 340 {
            bucket = 300
        } else {
            bucket = nil
        }

        guard let threshold = bucket else { return }
        let key = "step-\(stepIndex)-\(threshold)"
        guard key != lastSpokenStepKey else { return }
        lastSpokenStepKey = key

        let action: String
        if maneuver == .roundabout, let exitNum = roundaboutExit {
            action = "vào vòng xuyến, đi theo lối ra thứ \(exitNum)"
        } else {
            action = maneuver.shortVietnameseLabel.lowercased()
        }
        let roadSuffix = roadName.isEmpty ? "" : " vào \(roadName)"

        if threshold == 30 {
            speak("Sắp đến chỗ rẽ, \(action)\(roadSuffix).")
        } else {
            speak("Sau \(threshold) mét, \(action)\(roadSuffix).")
        }
    }

    func announceOverspeedIfNeeded(currentKmh: Int, limitKmh: Int) {
        guard !isMuted, limitKmh > 0 else { return }
        let now = Date()
        guard now.timeIntervalSince(lastOverspeedSpokenAt) >= 15 else { return }
        lastOverspeedSpokenAt = now
        speak("Cảnh báo quá tốc độ, giới hạn \(limitKmh) kilômét trên giờ.")
    }

    func speak(_ text: String) {
        guard !isMuted, !text.isEmpty else { return }
        prepareAudioSession()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "vi-VN") ?? AVSpeechSynthesisVoice(language: "vi")
        utterance.rate = 0.51
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        synthesizer.speak(utterance)
    }
}

extension VoiceGuidanceService: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = true }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}

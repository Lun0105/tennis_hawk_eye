import AVFoundation

/// 語音播報；球員離手機很遠時的主要回饋。
@MainActor
final class Announcer {
    private let synthesizer = AVSpeechSynthesizer()
    var isEnabled = true

    func say(_ text: String) {
        guard isEnabled else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "zh-TW")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        // 新的判決比還沒唸完的舊消息重要。
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(u)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        // 讓其他 app 的音樂恢復原本音量。
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

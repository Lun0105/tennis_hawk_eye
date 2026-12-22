import SwiftUI
import TennisCore

@MainActor @Observable
final class AppModel {
    enum Screen {
        case setup
        case match(LiveMatch)
    }

    private(set) var screen: Screen = .setup
    var setup: MatchSetup { didSet { save() } }
    var errorMessage: String?

    private static let key = "matchSetup"

    init() {
        ClipRecorder.removeLeftovers()
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(MatchSetup.self, from: data) {
            setup = saved
        } else {
            setup = MatchSetup()
        }
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(setup), forKey: Self.key)
    }

    func start(with source: LiveMatch.SourceKind) {
        do {
            let match = try setup.makeMatch()
            screen = .match(LiveMatch(setup: setup, match: match, source: source))
        } catch {
            errorMessage = "設定有誤，請檢查球員人數、發球順序與分數。"
        }
    }

    func endMatch() {
        if case .match(let live) = screen { live.stop() }
        screen = .setup
    }
}

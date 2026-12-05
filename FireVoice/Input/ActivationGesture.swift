import Foundation

struct ActivationGesture {
    enum Event { case down, release, space, timer, chord }
    enum Action { case arm, hold, handsFree, finish, cancel }
    private enum State {
        case idle
        case pressed(Double)
        case waiting(Double)
        case held, latched
    }
    private var state = State.idle
    static let holdDelay = 0.22
    static let doubleTapDelay = 0.32

    var deadline: Double? {
        switch state {
        case .pressed(let time): time + Self.holdDelay
        case .waiting(let time): time + Self.doubleTapDelay
        default: nil
        }
    }

    mutating func handle(_ event: Event, at now: Double) -> [Action] {
        var actions: [Action] = []
        if let deadline, now >= deadline {
            switch state {
            case .pressed:
                state = .held
                actions.append(.hold)
            case .waiting:
                state = .idle
                actions.append(.cancel)
            default: break
            }
        }
        switch (state, event) {
        case (.idle, .down):
            state = .pressed(now)
            actions.append(.arm)
        case (.pressed, .release):
            state = .waiting(now)
        case (.waiting, .down), (.held, .space):
            state = .latched
            actions.append(.handsFree)
        case (.latched, .down), (.held, .release):
            state = .idle
            actions.append(.finish)
        case (.pressed, .chord), (.waiting, .chord), (.held, .chord):
            state = .idle
            actions.append(.cancel)
        default: break
        }
        return actions
    }
}

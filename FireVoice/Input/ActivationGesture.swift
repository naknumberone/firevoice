import Foundation

struct ActivationGesture {
    enum Event { case down, release, space, timer, chord }
    enum Action { case arm, hold, handsFree, finish, cancel, dismiss }
    private enum State {
        case idle
        case pressed(Double, second: Bool)
        case waiting(Double)
        case held, latched, endingPress
    }
    private var state = State.idle
    static let holdDelay = 0.22
    static let doubleTapDelay = 0.32

    var deadline: Double? {
        switch state {
        case .pressed(let time, _): time + Self.holdDelay
        case .waiting(let time): time + Self.doubleTapDelay
        default: nil
        }
    }

    mutating func handle(_ event: Event, at now: Double) -> [Action] {
        var actions = advance(at: now)
        switch (state, event) {
        case (.idle, .down):
            state = .pressed(now, second: false)
            actions.append(.arm)
        case (.pressed(_, false), .release):
            state = .waiting(now)
        case (.waiting, .down):
            state = .pressed(now, second: true)
        case (.pressed(_, true), .release), (.held, .space):
            state = .latched
            actions.append(.handsFree)
        case (.latched, .down):
            state = .endingPress
        case (.endingPress, .chord):
            state = .latched
        case (.endingPress, .release), (.held, .release):
            state = .idle
            actions.append(.finish)
        case (.pressed, .chord), (.waiting, .chord), (.held, .chord):
            state = .idle
            actions.append(.cancel)
        default: break
        }
        return actions
    }
    private mutating func advance(at now: Double) -> [Action] {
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
        return actions
    }

}

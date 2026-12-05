import Testing

@testable import FireVoice

struct GestureTests {
    @Test func doubleTapKeepsOneRecordingUntilThirdPress() {
        var gesture = ActivationGesture()
        #expect(gesture.handle(.down, at: 0) == [.arm])
        #expect(gesture.handle(.release, at: 0.06).isEmpty)
        #expect(gesture.handle(.down, at: 0.2) == [.handsFree])
        #expect(gesture.handle(.release, at: 0.25).isEmpty)
        #expect(gesture.handle(.down, at: 2) == [.finish])
        #expect(gesture.handle(.release, at: 2.1).isEmpty)
    }

    @Test func holdAndChords() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 1)
        #expect(gesture.handle(.chord, at: 1.1) == [.cancel])
        _ = gesture.handle(.down, at: 2)
        #expect(gesture.handle(.timer, at: 2.5) == [.hold])
        #expect(gesture.handle(.space, at: 3) == [.handsFree])
        #expect(gesture.handle(.release, at: 3.1).isEmpty)
    }

    @Test func singleTapExpiresAndHoldFinishesOnRelease() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 1)
        _ = gesture.handle(.release, at: 1.05)
        #expect(gesture.handle(.timer, at: 1.8) == [.cancel])
        _ = gesture.handle(.down, at: 2)
        #expect(gesture.handle(.release, at: 2.7) == [.hold, .finish])
    }
}

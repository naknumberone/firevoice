import Testing

@testable import FireVoice

struct GestureTests {
    @Test func doubleTapKeepsOneRecordingUntilThirdPress() {
        var gesture = ActivationGesture()
        #expect(gesture.handle(.down, at: 0) == [.arm])
        #expect(gesture.handle(.release, at: 0.06).isEmpty)
        #expect(gesture.handle(.down, at: 0.2).isEmpty)
        #expect(gesture.handle(.release, at: 0.25) == [.handsFree])
        #expect(gesture.handle(.down, at: 2).isEmpty)
        #expect(gesture.handle(.release, at: 2.1) == [.finish])
    }

    @Test func secondPressUsedAsWordNavigationDoesNotLatch() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 0)
        _ = gesture.handle(.release, at: 0.05)
        #expect(gesture.handle(.down, at: 0.15).isEmpty)
        #expect(gesture.handle(.chord, at: 0.18) == [.cancel])
        #expect(gesture.handle(.release, at: 0.24).isEmpty)
    }

    @Test func chordCancelsPendingHold() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 1)
        #expect(gesture.handle(.chord, at: 1.1) == [.cancel])
    }

    @Test func spaceDuringHoldStartsHandsFree() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 2)
        #expect(gesture.handle(.timer, at: 2.5) == [.hold])
        #expect(gesture.handle(.space, at: 3) == [.handsFree])
        #expect(gesture.handle(.release, at: 3.1).isEmpty)
    }

    @Test func navigationDuringHandsFreeKeepsRecordingUntilStandaloneTap() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 0)
        _ = gesture.handle(.release, at: 0.04)
        _ = gesture.handle(.down, at: 0.12)
        _ = gesture.handle(.release, at: 0.16)
        #expect(gesture.handle(.down, at: 1).isEmpty)
        #expect(gesture.handle(.chord, at: 1.05).isEmpty)
        #expect(gesture.handle(.release, at: 1.08).isEmpty)
        #expect(gesture.handle(.down, at: 2).isEmpty)
        #expect(gesture.handle(.release, at: 2.04) == [.finish])
    }

    @Test func singleTapExpires() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 1)
        _ = gesture.handle(.release, at: 1.05)
        #expect(gesture.handle(.timer, at: 1.8) == [.cancel])
    }

    @Test func holdFinishesOnRelease() {
        var gesture = ActivationGesture()
        _ = gesture.handle(.down, at: 2)
        #expect(gesture.handle(.release, at: 2.7) == [.hold, .finish])
    }
}

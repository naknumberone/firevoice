import Foundation
import Testing

@testable import FireVoice

struct HTTPTimingTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    @Test func newConnectionSplitsTheRequestIntoConnectionTransferAndWaiting() {
        let timing = HTTPTiming(
            reused: false, bytes: 4_096,
            connect: (start, start + 0.120), request: (start + 0.121, start + 0.300),
            response: (start + 1.500, start + 1.520))
        #expect(
            timing.event.text
                == "http.metrics reused=false connectMs=120 sendMs=179 waitMs=1200 receiveMs=20 bytes=4096"
        )
    }

    @Test func reusedConnectionReportsNoConnectionTime() {
        let timing = HTTPTiming(
            reused: true, bytes: 0, connect: (nil, nil),
            request: (start, start + 0.002), response: (start + 0.250, nil))
        #expect(
            timing.event.text
                == "http.metrics reused=true connectMs=0 sendMs=2 waitMs=248 receiveMs=0 bytes=0")
    }
}

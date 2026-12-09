import Foundation

/// Finds the pauses in the upload audio and splits it there, so that the earlier parts of a
/// long recording are transcribed while the user is still speaking.
///
/// A pause is audio near the noise of the room, measured in 32 ms frames. The voice activity
/// model decides in 256 ms blocks and keeps the room noise of a quiet microphone as speech.
struct PartSplitter {
    /// Levels in decibels above one unit of 16-bit PCM. Below `silence` the audio is digital
    /// silence. A pause lies within `margin` of the room noise, in a recording whose speech
    /// stands at least `contrast` above that noise.
    private static let silence = 18.0
    private static let margin = 6
    private static let contrast = 15

    private let policy: SegmentPolicy
    private let frameBytes: Int
    private let bytesPerSecond: Double
    /// Audio that does not fill a frame yet.
    private var rest = Data()
    /// The quiet frames in a row, held until speech resumes.
    private var quiet = Data()
    /// Audio after a pause. It opens a new part once enough speech follows the pause.
    private var opening: Data?
    private var openingSpeech = 0
    private var partBytes = 0
    /// Frames heard so far, by whole decibel.
    private var levels = [Int](repeating: 0, count: 100)
    private var frames = 0
    private var quietFrames = 0
    /// Pauses from 200 ms, from 300 ms and from 500 ms.
    private var found = [0, 0, 0]
    private var longest = 0
    private var parts = 1
    /// Offsets in the audio last returned by `process` where a new upload part begins.
    private(set) var cuts: [Int] = []

    init(sampleRate: Double, policy: SegmentPolicy) {
        self.policy = policy
        frameBytes = Int((sampleRate * 0.032).rounded()) * 2
        bytesPerSecond = sampleRate * 2
    }

    /// What was found, for tuning where an upload may be split.
    var summary: DiagnosticMessage {
        let pauses: DiagnosticMessage =
            "from200=\(found[0]) from300=\(found[1]) from500=\(found[2]) longestMs=\(longest)"
        return "upload.split frames=\(frames) quiet=\(quietFrames) \(pauses) parts=\(parts)"
    }

    mutating func process(_ audio: Data) -> Data {
        var output = Data()
        cuts.removeAll()
        rest.append(audio)
        var start = rest.startIndex
        while rest.endIndex - start >= frameBytes {
            take(rest[start..<(start + frameBytes)], into: &output)
            start += frameBytes
        }
        rest = Data(rest[start...])
        return output
    }

    /// Returns what is left. The end of a recording opens no part.
    mutating func finish(_ last: Data) -> Data {
        var output = Data()
        cuts.removeAll()
        if !quiet.isEmpty { count(pause: seconds(quiet.count)) }
        for audio in [quiet, rest, last] { emit(audio, into: &output) }
        // Speech too brief to open a part stays in the part before it.
        if let opening { output.append(opening) }
        opening = nil
        quiet.removeAll()
        rest.removeAll()
        return output
    }

    private mutating func take(_ frame: Data, into output: inout Data) {
        frames += 1
        if isQuiet(frame) {
            quietFrames += 1
            quiet.append(frame)
            return
        }
        if !quiet.isEmpty { endPause(into: &output) }
        emit(frame, into: &output)
        guard opening != nil else { return }
        openingSpeech += frame.count
        if seconds(openingSpeech) >= policy.confirmation { confirmPart(in: &output) }
    }

    /// Speech resumed. The pause is shared: its first half ends the part, the rest begins the
    /// next one.
    private mutating func endPause(into output: inout Data) {
        let pause = seconds(quiet.count)
        count(pause: pause)
        if opening == nil, policy.endsPart(after: seconds(partBytes), pause: pause) {
            let half = quiet.count / 4 * 2
            emit(quiet.prefix(half), into: &output)
            opening = Data(quiet.dropFirst(half))
        } else {
            emit(quiet, into: &output)
        }
        quiet.removeAll(keepingCapacity: true)
    }

    /// The part before the pause is closed only here, so a click before the key is released
    /// never becomes a part of its own.
    private mutating func confirmPart(in output: inout Data) {
        guard let opening else { return }
        cuts.append(output.count)
        output.append(opening)
        partBytes = opening.count
        parts += 1
        self.opening = nil
        openingSpeech = 0
    }

    private mutating func emit(_ audio: Data, into output: inout Data) {
        if opening != nil {
            opening?.append(audio)
        } else {
            output.append(audio)
            partBytes += audio.count
        }
    }

    private mutating func isQuiet(_ frame: Data) -> Bool {
        let loudness = Self.level(of: frame)
        levels[min(Int(loudness), levels.count - 1)] += 1
        if loudness < Self.silence { return true }
        // The quietest tenth of the frames so far is the room. Its level is not known until
        // a second of audio has been heard, and it is no floor while everything is as loud.
        guard frames > 31 else { return false }
        let room = level(below: 10)
        return level(below: 90) - room >= Self.contrast && Int(loudness) < room + Self.margin
    }

    /// The level that the given percentage of the frames heard so far do not exceed.
    private func level(below percentage: Int) -> Int {
        var counted = 0
        for (level, count) in levels.enumerated() {
            counted += count
            if counted * 100 >= frames * percentage { return level }
        }
        return levels.count - 1
    }

    /// Decibels above one unit of 16-bit PCM. A microphone's DC offset is not sound, so the
    /// level is measured around the mean of the frame.
    private static func level(of frame: Data) -> Double {
        var sum = 0.0
        var squares = 0.0
        frame.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count - 1, by: 2) {
                let raw = bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                let sample = Double(Int16(littleEndian: raw))
                sum += sample
                squares += sample * sample
            }
        }
        let count = Double(frame.count / 2)
        let mean = sum / count
        return 10 * log10(max(squares / count - mean * mean, 1))
    }

    private mutating func count(pause: Double) {
        let milliseconds = Int((pause * 1000).rounded())
        longest = max(longest, milliseconds)
        if milliseconds >= 500 {
            found[2] += 1
        } else if milliseconds >= 300 {
            found[1] += 1
        } else if milliseconds >= 200 {
            found[0] += 1
        }
    }

    private func seconds(_ bytes: Int) -> Double { Double(bytes) / bytesPerSecond }
}

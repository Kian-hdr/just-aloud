// just-aloud-audio — CoreAudio utilities for Just Aloud
// Usage: just-aloud-audio is-muted     → exit 0 if muted, 1 if not
//        just-aloud-audio unmute       → exit 0 on success, 1 on failure
//        just-aloud-audio play-queue   → gapless, externally controllable audio queue player

import AVFoundation
import CoreAudio
import Foundation
import NaturalLanguage

// Fail the line protocol explicitly rather than hanging the caller or claiming
// that a sentence which never played has finished successfully.
private func queueFailure(_ message: String) -> Never {
    writePlaybackState("idle")
    fputs("ERROR: \(message)\n", stderr)
    print("ERROR")
    fflush(stdout)
    exit(1)
}

// Honor the same temporary-directory contract as the shell worker. Foundation
// may otherwise resolve a different user temp directory than an injected TMPDIR.
private let audioRuntimeDirectory: String = {
    if let path = ProcessInfo.processInfo.environment["TMPDIR"], path.hasPrefix("/") { return path }
    return NSTemporaryDirectory()
}()
private let playbackStateFile = (audioRuntimeDirectory as NSString)
    .appendingPathComponent("just_aloud_audio_state")

private func writePlaybackState(_ state: String) {
    try? (state + "\n").write(
        toFile: playbackStateFile,
        atomically: true,
        encoding: .utf8)
}

func getDefaultOutputDevice() -> AudioDeviceID? {
    var deviceID: AudioDeviceID = kAudioObjectUnknown
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(AudioObjectID(kAudioObjectSystemObject), &address) else {
        return nil
    }
    let err = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
    )
    return (err == noErr && deviceID != kAudioObjectUnknown) ? deviceID : nil
}

func isMuted() -> Bool {
    guard let deviceID = getDefaultOutputDevice() else { return false }
    var muted: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(deviceID, &address) else { return false }
    let err = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
    return err == noErr && muted == 1
}

func unmute() -> Bool {
    guard let deviceID = getDefaultOutputDevice() else { return false }
    var muted: UInt32 = 0
    let size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(deviceID, &address) else { return false }
    let err = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &muted)
    return err == noErr
}

// ── play-queue: gapless audio queue player ───────────────────────
// Reads tab-separated lines from stdin:
//   filepath\tepoch\toffset\tsent_len\tstatus_file\tpause_ms\tplayback_rate
// Outputs to stdout:
//   duration   (float, immediately after prepareToPlay)
//   DONE       (after playback finishes)
// Writes STATUS_FILE with: epoch\nduration\noffset\nsent_len\n

private struct PlayItem {
    let index: Int
    let file: AVAudioFile?
    let streamPath: String?
    let duration: Double
    let rate: Float
    let epoch: String
    let offset: String
    let sentLen: String
    let statusFile: String
    let pauseMs: Int
}

private struct StreamRenderWatchdog {
    enum Outcome {
        case finished
        case stalled
    }

    private var furthestFrame: AVAudioFramePosition?
    private var lastProgress: TimeInterval?
    private var reachedTail: TimeInterval?

    mutating func noteCompletion(at time: TimeInterval) {
        lastProgress = time
    }

    mutating func check(frame: AVAudioFramePosition, at time: TimeInterval,
                        renderedTail: Bool, outputLatency: TimeInterval) -> Outcome? {
        if furthestFrame.map({ frame > $0 }) ?? true {
            furthestFrame = frame
            lastProgress = time
        }
        if renderedTail {
            if reachedTail == nil { reachedTail = time }
            // Give already-rendered samples time to leave the device before
            // treating a missing final callback as a completed sentence.
            if let reachedTail, time - reachedTail >= outputLatency + 0.25 { return .finished }
        } else {
            reachedTail = nil
        }
        if let lastProgress, time - lastProgress >= max(5, outputLatency + 2) { return .stalled }
        return nil
    }
}

class QueuePlayer: NSObject {
    private var queue: [PlayItem] = []
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitch: AVAudioUnitTimePitch?
    private var current: PlayItem?
    private var playing = false
    private var paused = false
    private var stdinOpen = true
    private var scheduledStartFrame: AVAudioFramePosition = 0
    private var playbackToken = 0
    private var sentencePauseOverrideMs: Int?
    private var controlTimer: Timer?
    private var streamTimer: Timer?
    private var streamReadFrame: AVAudioFramePosition = 0
    private var streamPendingBuffers = 0
    private var streamPendingFrames: AVAudioFramePosition = 0
    private var streamPlayerStarted = false
    private var streamWatchdog = StreamRenderWatchdog()
    private var streamHandle: FileHandle?
    private let streamSampleRate = 24_000.0

    private func streamTrace(_ event: String) {
        if ProcessInfo.processInfo.environment["JUST_ALOUD_STREAM_TRACE"] == "1" {
            fputs("STREAM \(event)\n", stderr)
            fflush(stderr)
        }
    }
    private let controlFile = (audioRuntimeDirectory as NSString)
        .appendingPathComponent("just_aloud_audio_control")

    func start() {
        // Discard commands left behind by an earlier, terminated player.
        try? FileManager.default.removeItem(atPath: controlFile)
        try? FileManager.default.removeItem(atPath: playbackStateFile)
        controlTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            self?.consumeControls()
        }

        DispatchQueue.global().async { [self] in
            var receivedItems = 0
            while let line = readLine() {
                let parts = line.split(separator: "\t", maxSplits: 7, omittingEmptySubsequences: false)
                guard parts.count >= 5 else { queueFailure("invalid playback record") }
                let path = String(parts[0])
                let streaming = parts.count == 8 && parts[7] == "pcm-stream"
                if parts.count == 8 && !streaming { queueFailure("invalid streaming record") }
                let file: AVAudioFile?
                if streaming {
                    file = nil
                } else {
                    guard let readable = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
                          readable.length > 0, readable.processingFormat.sampleRate > 0 else {
                        queueFailure("cannot open generated audio or audio is empty")
                    }
                    file = readable
                }
                let requestedRate = Float(parts.count >= 7 ? (Double(parts[6]) ?? 1.0) : 1.0)
                guard requestedRate.isFinite else { queueFailure("invalid playback rate") }
                let rate = min(max(requestedRate, 0.5), 4.0)
                let sourceDuration = file.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
                let effectiveDuration = sourceDuration / Double(rate)
                let pauseMs = parts.count >= 6 ? (Int(parts[5]) ?? 0) : 0
                receivedItems += 1
                let item = PlayItem(
                    index: receivedItems,
                    file: file,
                    streamPath: streaming ? path : nil,
                    duration: effectiveDuration,
                    rate: rate,
                    epoch: String(parts[1]),
                    offset: String(parts[2]),
                    sentLen: String(parts[3]),
                    statusFile: String(parts[4]),
                    pauseMs: pauseMs
                )
                DispatchQueue.main.async { [self] in
                    // Print duration immediately so bash can generate the next sentence
                    print(String(format: "%.3f", effectiveDuration))
                    fflush(stdout)
                    self.queue.append(item)
                    if !self.playing { self.playNext() }
                }
            }
            DispatchQueue.main.async { [self] in
                self.stdinOpen = false
                if !self.playing { CFRunLoopStop(CFRunLoopGetMain()) }
            }
        }
    }

    private func playNext() {
        // Sentence generation and configured inter-sentence pauses are standby,
        // not active audio playback.
        writePlaybackState("idle")
        streamTimer?.invalidate()
        streamTimer = nil
        try? streamHandle?.close()
        streamHandle = nil
        streamPendingBuffers = 0
        streamPendingFrames = 0
        streamPlayerStarted = false
        streamWatchdog = StreamRenderWatchdog()
        guard !queue.isEmpty else {
            if !usesStreamGraph || !stdinOpen {
                engine?.stop()
                engine = nil
                playerNode = nil
                timePitch = nil
                usesStreamGraph = false
            }
            current = nil
            playing = false
            // Preserve an explicit pause while waiting for the next sentence.
            if !stdinOpen { CFRunLoopStop(CFRunLoopGetMain()) }
            return
        }
        playing = true
        let item = queue.removeFirst()
        current = item

        let startPlaying = { [weak self] in
            guard let self = self else { return }
            let status = "\(item.epoch)\n\(String(format: "%.3f", item.duration))\n\(item.offset)\n\(item.sentLen)\n" + (item.streamPath == nil ? "" : "pcm-stream\n")
            try? status.write(toFile: item.statusFile, atomically: true, encoding: .utf8)
            if item.streamPath != nil { self.playStream(item) } else { self.play(item) }
        }

        let effectivePause = sentencePauseOverrideMs ?? item.pauseMs
        if let directory = ProcessInfo.processInfo.environment["JUST_ALOUD_RECORDING_DIR"] {
            let path = URL(fileURLWithPath: directory).appendingPathComponent("pause-\(item.index).txt")
            try? String(effectivePause).write(to: path, atomically: true, encoding: .utf8)
        }
        let delay = Double(effectivePause) / 1000.0
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: startPlaying)
        } else {
            startPlaying()
        }
    }

    private var usesStreamGraph = false

    private func play(_ item: PlayItem) {
        engine?.stop()
        usesStreamGraph = false
        guard let file = item.file else { queueFailure("missing generated audio") }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        pitch.rate = item.rate
        pitch.pitch = 0

        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: file.processingFormat)
        engine.connect(pitch, to: engine.mainMixerNode, format: file.processingFormat)

        self.engine = engine
        self.playerNode = player
        self.timePitch = pitch
        scheduledStartFrame = 0
        playbackToken += 1
        let token = playbackToken

        do {
            try engine.start()
            schedule(item, from: 0, token: token)
            if paused {
                writePlaybackState("paused")
            } else {
                player.play()
                writePlaybackState("playing")
            }
        } catch {
            queueFailure("audio playback could not start")
        }
    }

    private func schedule(_ item: PlayItem, from frame: AVAudioFramePosition, token: Int) {
        guard let file = item.file else { queueFailure("missing generated audio") }
        let remaining = max(0, file.length - frame)
        guard remaining > 0 else {
            finishCurrent(token: token)
            return
        }
        let frameCount = AVAudioFrameCount(min(remaining, AVAudioFramePosition(UInt32.max)))
        playerNode?.scheduleSegment(
            file,
            startingFrame: frame,
            frameCount: frameCount,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.finishCurrent(token: token) }
        }
    }

    private func finishCurrent(token: Int) {
        guard token == playbackToken else { return }
        // Stopping the node can deliver callbacks for buffers that belonged
        // to this sentence even after the next sentence has been queued.
        playbackToken += 1
        writePlaybackState("idle")
        streamTimer?.invalidate()
        streamTimer = nil
        try? streamHandle?.close()
        streamHandle = nil
        if usesStreamGraph {
            playerNode?.stop()
        } else {
            engine?.stop()
        }
        print("DONE")
        fflush(stdout)
        playNext()
    }

    private func currentSourceFrame() -> AVAudioFramePosition {
        guard let player = playerNode,
              let renderTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: renderTime) else {
            return scheduledStartFrame
        }
        let frame = scheduledStartFrame + max(0, playerTime.sampleTime)
        return current?.streamPath == nil ? frame : min(frame, streamReadFrame)
    }

    private func setPaused(_ shouldPause: Bool) {
        guard playing, current != nil else {
            paused = shouldPause
            return
        }
        if paused != shouldPause { streamWatchdog = StreamRenderWatchdog() }
        if shouldPause && !paused {
            playerNode?.pause()
            paused = true
            writePlaybackState("paused")
        } else if !shouldPause && paused {
            paused = false
            if current?.streamPath != nil && streamPendingBuffers == 0 {
                writePlaybackState("idle")
            } else {
                playerNode?.play()
                writePlaybackState("playing")
            }
        }
    }

    private func seek(byOutputSeconds seconds: Double) {
        guard let item = current, let player = playerNode else { return }
        if let path = item.streamPath {
            let received = receivedStreamFrames(path)
            guard received > 1 else { return }
            let delta = AVAudioFramePosition((seconds * streamSampleRate * Double(item.rate)).rounded())
            let target = min(max(0, currentSourceFrame() + delta), received - 1)
            playbackToken += 1
            player.stop()
            streamReadFrame = target
            scheduledStartFrame = target
            streamPendingBuffers = 0
            streamPendingFrames = 0
            streamPlayerStarted = false
            streamWatchdog = StreamRenderWatchdog()
            streamTrace("seek frame=\(target) received=\(received) paused=\(paused)")
            pumpStream(item)
            return
        }
        guard let file = item.file, file.length > 1 else { return }
        let sourceDelta = seconds * file.processingFormat.sampleRate * Double(item.rate)
        let target = min(max(AVAudioFramePosition(0), currentSourceFrame() + AVAudioFramePosition(sourceDelta.rounded())), file.length - 1)
        playbackToken += 1
        let token = playbackToken
        player.stop()
        scheduledStartFrame = target
        schedule(item, from: target, token: token)
        if paused {
            writePlaybackState("paused")
        } else {
            player.play()
            writePlaybackState("playing")
        }
    }

    private func receivedStreamFrames(_ path: String) -> AVAudioFramePosition {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        return bytes / 2
    }

    private func playStream(_ item: PlayItem) {
        // All cloud PCM sentences share one format. Keep the output engine
        // active across sentence boundaries and reset only the source timeline.
        if !usesStreamGraph {
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let pitch = AVAudioUnitTimePitch()
            let format = AVAudioFormat(standardFormatWithSampleRate: streamSampleRate, channels: 1)!
            engine.attach(player)
            engine.attach(pitch)
            engine.connect(player, to: pitch, format: format)
            engine.connect(pitch, to: engine.mainMixerNode, format: format)
            self.engine = engine
            playerNode = player
            timePitch = pitch
            usesStreamGraph = true
            streamTrace("graph configured")
        }
        timePitch?.rate = item.rate
        streamReadFrame = 0
        scheduledStartFrame = 0
        streamPendingBuffers = 0
        streamPendingFrames = 0
        streamPlayerStarted = false
        playbackToken += 1
        // Do not activate output until valid response headers and PCM arrive.
        streamTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            self?.pumpStream(item)
        }
        writeStreamWaitingState()
        pumpStream(item)
    }

    private func pumpStream(_ item: PlayItem) {
        guard current?.index == item.index, let path = item.streamPath else { return }
        let marker = (try? String(contentsOfFile: path + ".done", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        // A producer opening a marker before writing must not fail playback.
        let terminal = marker?.isEmpty == false ? marker : nil
        if let terminal, terminal != "OK" { queueFailure("stream generation failed") }
        let ready = (try? String(contentsOfFile: path + ".ready", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
        if !ready {
            if terminal != nil { queueFailure("stream response was not accepted") }
            return
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        if terminal == "OK" && (bytes == 0 || bytes % 2 != 0) { queueFailure("stream audio is empty or truncated") }
        let availableFrames = bytes / 2
        let duration = Double(availableFrames) / streamSampleRate / Double(item.rate)
        let status = "\(item.epoch)\n\(String(format: "%.3f", duration))\n\(item.offset)\n\(item.sentLen)\npcm-stream\n"
        try? status.write(toFile: item.statusFile, atomically: true, encoding: .utf8)
        if streamHandle == nil && availableFrames > 0 {
            do { streamHandle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path)) }
            catch { queueFailure("cannot read streaming audio") }
        }
        // dataPlayedBack callbacks include output-device latency. Queue enough
        // *output* time to cover Bluetooth latency at every playback rate, and
        // wait for a small jitter reserve before starting/restarting the node.
        // Keep the remainder on disk so long passages do not grow RAM usage.
        let outputLatency = max(0, engine?.outputNode.presentationLatency ?? 0)
        let queueFrames = AVAudioFramePosition(ceil((1.5 + outputLatency) * streamSampleRate * Double(item.rate)))
        let prebufferFrames = AVAudioFramePosition(ceil(0.35 * streamSampleRate * Double(item.rate)))
        if !streamPlayerStarted && terminal == nil && availableFrames - scheduledStartFrame < prebufferFrames {
            writeStreamWaitingState()
            return
        }
        let token = playbackToken
        let format = AVAudioFormat(standardFormatWithSampleRate: streamSampleRate, channels: 1)!
        while streamPendingFrames < queueFrames && streamReadFrame < availableFrames {
            let count = Int(min(2400, availableFrames - streamReadFrame))
            // Coalesce incoming packets rather than queueing many tiny buffers.
            if count < 2400 && terminal == nil { break }
            let data: Data
            do {
                try streamHandle?.seek(toOffset: UInt64(streamReadFrame * 2))
                guard let received = try streamHandle?.read(upToCount: count * 2), received.count == count * 2 else {
                    queueFailure("stream audio could not be read")
                }
                data = received
            } catch { queueFailure("stream audio could not be read") }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let output = buffer.floatChannelData?[0] else { queueFailure("stream buffer unavailable") }
            buffer.frameLength = AVAudioFrameCount(count)
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for index in 0..<count {
                    let value = UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8
                    output[index] = Float(Int16(bitPattern: value)) / 32768
                }
            }
            streamTrace("schedule frame=\(streamReadFrame) frames=\(count) terminal=\(terminal ?? "pending")")
            streamReadFrame += AVAudioFramePosition(count)
            streamPendingBuffers += 1
            streamPendingFrames += AVAudioFramePosition(count)
            playerNode?.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, token == self.playbackToken else { return }
                    self.streamPendingBuffers -= 1
                    self.streamPendingFrames -= AVAudioFramePosition(count)
                    self.streamWatchdog.noteCompletion(at: ProcessInfo.processInfo.systemUptime)
                    if self.streamPendingBuffers == 0 {
                        // Reset the node timeline across an underrun so source
                        // positions never advance through missing network audio.
                        self.playerNode?.stop()
                        self.scheduledStartFrame = self.streamReadFrame
                        self.streamPlayerStarted = false
                        self.streamWatchdog = StreamRenderWatchdog()
                        self.writeStreamWaitingState()
                    }
                    self.pumpStream(item)
                }
            }
        }
        if streamPendingBuffers > 0 && !streamPlayerStarted {
            do { if engine?.isRunning != true { try engine?.start() } }
            catch { queueFailure("stream audio playback could not start") }
            streamPlayerStarted = true
            streamTrace("start queuedFrames=\(streamPendingFrames) rate=\(item.rate) outputLatency=\(outputLatency)")
            if paused { writePlaybackState("paused") }
            else { playerNode?.play(); writePlaybackState("playing") }
        }
        if terminal == "OK" && streamPendingBuffers == 0 && streamReadFrame >= availableFrames {
            streamTrace("complete frame=\(streamReadFrame)")
            finishCurrent(token: playbackToken)
            return
        }
        // A device or graph transition can leave buffers queued with no
        // callback. Do not treat a network gap or user pause as stalled audio.
        if !paused && streamPlayerStarted && streamPendingBuffers > 0 {
            let frame = currentSourceFrame()
            let renderedTail = terminal == "OK" && frame >= availableFrames
                && engine?.isRunning == true && playerNode?.isPlaying == true
            switch streamWatchdog.check(frame: frame, at: ProcessInfo.processInfo.systemUptime,
                                        renderedTail: renderedTail, outputLatency: outputLatency) {
            case .finished:
                streamTrace("complete frame=\(frame) confirmed by render position")
                finishCurrent(token: playbackToken)
            case .stalled:
                queueFailure("audio output stopped progressing")
            case nil:
                break
            }
        }
    }

    private func writeStreamWaitingState() {
        writePlaybackState(paused ? "paused" : "idle")
    }

    private func consumeControls() {
        guard let data = FileManager.default.contents(atPath: controlFile),
              let commands = String(data: data, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(atPath: controlFile)

        for rawCommand in commands.components(separatedBy: .newlines) {
            let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            switch command {
            case "pause":
                setPaused(true)
            case "play":
                setPaused(false)
            case "toggle":
                setPaused(!paused)
            case "seek:-10":
                seek(byOutputSeconds: -10)
            case "seek:10":
                seek(byOutputSeconds: 10)
            default:
                if command.hasPrefix("sentence-pause:"),
                   let value = Int(command.dropFirst("sentence-pause:".count)),
                   value >= 0, value <= 5_000 {
                    sentencePauseOverrideMs = value
                }
                continue
            }
        }
    }
}

func runPlayQueue() -> Never {
    signal(SIGTERM) { _ in exit(0) }
    signal(SIGINT) { _ in exit(0) }
    let qp = QueuePlayer()
    qp.start()
    CFRunLoopRun()
    exit(0)
}

// Offline export reads only already-generated local files. No provider calls.
private struct RecordingChunk {
    let url: URL
    let rate: Float
    let pauseMs: Int
}

private enum RecordingError: Error { case invalidManifest, renderFailed }

private func recordingChunks(at directory: URL) throws -> [RecordingChunk] {
    let manifest = try String(contentsOf: directory.appendingPathComponent("manifest.tsv"), encoding: .utf8)
    let lines = manifest.split(separator: "\n")
    guard !lines.isEmpty else { throw RecordingError.invalidManifest }
    return try lines.enumerated().map { index, line in
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        let expectedName = "chunk-\(index + 1).audio"
        guard fields.count == 3, fields[0] == expectedName,
              let pause = Int(fields[1]), (0...5_000).contains(pause),
              let rate = Float(fields[2]), rate.isFinite, (0.5...4).contains(rate)
        else { throw RecordingError.invalidManifest }
        let url = directory.appendingPathComponent(expectedName)
        guard (try url.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true
        else { throw RecordingError.invalidManifest }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { throw RecordingError.invalidManifest }
        let appliedPause = (try? String(contentsOf: directory.appendingPathComponent("pause-\(index + 1).txt"), encoding: .utf8)).flatMap(Int.init) ?? pause
        return RecordingChunk(url: url, rate: rate,
                              pauseMs: index == 0 ? 0 : min(max(appliedPause, 0), 5_000))
    }
}

private func exportRecording(from directory: URL, to destination: URL) throws {
    guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("complete").path),
          !FileManager.default.fileExists(atPath: destination.path)
    else { throw RecordingError.invalidManifest }
    let chunks = try recordingChunks(at: directory)
    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    let output = try AVAudioFile(forWriting: destination, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
    ])
    let capacity: AVAudioFrameCount = 4096
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)!
    for chunk in chunks {
        var silenceFrames = Int64((Double(chunk.pauseMs) * 44.1).rounded())
        while silenceFrames > 0 {
            buffer.frameLength = AVAudioFrameCount(min(Int64(capacity), silenceFrames))
            memset(buffer.floatChannelData![0], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
            try output.write(from: buffer)
            silenceFrames -= Int64(buffer.frameLength)
        }
        let source = try AVAudioFile(forReading: chunk.url)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        pitch.rate = chunk.rate
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: source.processingFormat)
        engine.connect(pitch, to: engine.mainMixerNode, format: source.processingFormat)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: capacity)
        player.scheduleFile(source, at: nil)
        try engine.start()
        player.play()
        defer { engine.stop() }
        var remaining = Int64((Double(source.length) / source.processingFormat.sampleRate
                               / Double(chunk.rate) * format.sampleRate).rounded())
        var retries = 0
        while remaining > 0 {
            let count = AVAudioFrameCount(min(Int64(capacity), remaining))
            let status = try engine.renderOffline(count, to: buffer)
            switch status {
            case .success:
                guard buffer.frameLength > 0 else { throw RecordingError.renderFailed }
                try output.write(from: buffer)
                remaining -= Int64(buffer.frameLength)
                retries = 0
            case .cannotDoInCurrentContext:
                retries += 1
                if retries > 100 { throw RecordingError.renderFailed }
            default:
                throw RecordingError.renderFailed
            }
        }
    }
}

private func pcmToWav(from source: URL, to destination: URL) throws {
    let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
    let bytes = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    guard bytes > 0, bytes % 2 == 0, bytes <= UInt64(UInt32.max) - 36,
          !FileManager.default.fileExists(atPath: destination.path) else { throw RecordingError.invalidManifest }
    var header = Data()
    func ascii(_ value: String) { header.append(value.data(using: .ascii)!) }
    func uint16(_ value: UInt16) { var little = value.littleEndian; withUnsafeBytes(of: &little) { header.append(contentsOf: $0) } }
    func uint32(_ value: UInt32) { var little = value.littleEndian; withUnsafeBytes(of: &little) { header.append(contentsOf: $0) } }
    ascii("RIFF"); uint32(UInt32(bytes + 36)); ascii("WAVEfmt "); uint32(16)
    uint16(1); uint16(1); uint32(24_000); uint32(48_000); uint16(2); uint16(16)
    ascii("data"); uint32(UInt32(bytes))
    // O_EXCL avoids overwriting a file created between the existence check and open.
    let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw RecordingError.invalidManifest }
    let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close(); try? output.close() }
    try output.write(contentsOf: header)
    while let block = try input.read(upToCount: 65_536), !block.isEmpty { try output.write(contentsOf: block) }
}

// ── Main ─────────────────────────────────────────────────────────

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: just-aloud-audio <is-muted|unmute|play-queue>\n", stderr)
    exit(2)
}

switch CommandLine.arguments[1] {
case "supports-pcm-stream":
    print("pcm-stream-v1")
    exit(0)
case "pcm-to-wav":
    do {
        guard CommandLine.arguments.count == 4 else { throw RecordingError.invalidManifest }
        try pcmToWav(from: URL(fileURLWithPath: CommandLine.arguments[2]),
                     to: URL(fileURLWithPath: CommandLine.arguments[3]))
        exit(0)
    } catch {
        fputs("Streaming audio could not be archived.\n", stderr)
        exit(1)
    }
case "detect-language":
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let text = String(data: data, encoding: .utf8) ?? ""
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(text)
    let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
    if let language = recognizer.dominantLanguage,
       [.german, .english].contains(language),
       (hypotheses[language] ?? 0) >= 0.6 {
        print(language.rawValue)
    } else {
        print("")
    }
    exit(0)
case "check-recording", "export-recording":
    do {
        guard CommandLine.arguments.count >= 3 else { throw RecordingError.invalidManifest }
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        if CommandLine.arguments[1] == "check-recording" {
            _ = try recordingChunks(at: directory)
        } else {
            guard CommandLine.arguments.count == 4 else { throw RecordingError.invalidManifest }
            try exportRecording(from: directory, to: URL(fileURLWithPath: CommandLine.arguments[3]))
        }
        exit(0)
    } catch {
        // No transcript, voice identifier, credential, or private path in errors.
        fputs("Recording could not be exported. The complete original audio is required.\n", stderr)
        exit(1)
    }
case "is-muted":
    exit(isMuted() ? 0 : 1)
case "unmute":
    exit(unmute() ? 0 : 1)
case "play-queue":
    runPlayQueue()
default:
    fputs("Unknown command: \(CommandLine.arguments[1])\n", stderr)
    exit(2)
}

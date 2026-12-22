#if canImport(UIKit)
import AVFAudio
import OSLog
import Speech
import SwiftUI
import UIKit

/// Talking instead of typing, in the editor and when answering the agent, as in Familiar: what's said goes into the
/// field after whatever was already in it, as it's said. Heard on the phone where it can be: Apple's SpeechAnalyzer on
/// iOS 26 and later, which needs only the microphone, else SFSpeechRecognizer, which also asks for speech recognition.
/// Other audio keeps playing, quieter, and the screen stays on while it listens.
///
/// Offered only when the app's Info.plist says why it listens (NSMicrophoneUsageDescription, and
/// NSSpeechRecognitionUsageDescription for iPhones before iOS 26): asking without one would end the app.
@MainActor @Observable final class Dictation {
  private(set) var listening = false
  /// How loud the last moments were, 0 to 1, oldest first, for the waveform.
  private(set) var levels = [Double](repeating: 0, count: 72)
  /// The microphone or speech recognition was turned down, for the alert that opens Settings.
  var denied = false

  @ObservationIgnored private var text: Binding<String>?
  /// What was in the field when listening started, and what this last wrote there, so an edit made after stopping wins.
  @ObservationIgnored private var before = ""
  @ObservationIgnored private var wrote: String?
  @ObservationIgnored private var engine: AVAudioEngine?
  @ObservationIgnored private var recognizer: (any Recognizer)?
  @ObservationIgnored private var interruptions: NSObjectProtocol?
  /// Which stretch of listening is current; callbacks from an older one are dropped.
  @ObservationIgnored private var round = 0
  @ObservationIgnored private var lastLevelAt: TimeInterval = 0
  @ObservationIgnored private var loudest: Double = 0
  @ObservationIgnored private var asking = false

  nonisolated static let log = Logger(subsystem: "FamiliarSignals", category: "dictation")

  /// Whether this iPhone can turn speech into words, and the app says why it would listen.
  static var available: Bool {
    let info = Bundle.main.infoDictionary ?? [:]
    guard info["NSMicrophoneUsageDescription"] != nil else { return false }
    if modern { return true }
    return info["NSSpeechRecognitionUsageDescription"] != nil && (SFSpeechRecognizer()?.isAvailable ?? false)
  }

  /// SpeechAnalyzer: iOS 26 or later, on an iPhone that has it.
  private static var modern: Bool {
    #if compiler(>=6.2)
      if #available(iOS 26.0, *) { return SpeechTranscriber.isAvailable }
    #endif
    return false
  }

  /// Starts listening into `text`, or stops, keeping what was said to the last word.
  func toggle(_ text: Binding<String>, hints: [String]) {
    if listening { return stop() }
    guard !asking else { return }
    asking = true
    Task {
      defer { asking = false }
      guard await Self.allowed() else { denied = true; return }
      start(text, hints: hints)
    }
  }

  private func start(_ text: Binding<String>, hints: [String]) {
    round += 1
    let me = round
    self.text = text
    before = text.wrappedValue
    wrote = before
    levels = levels.map { _ in 0 }
    let heard: @Sendable (String) -> Void = { [weak self] spoken in Task { @MainActor in self?.heard(spoken, me) } }
    let ended: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.ended(me) } }
    var made: (any Recognizer)?
    do {
      let session = AVAudioSession.sharedInstance()
      // The phone's own microphone listens, so music dims rather than stops and AirPods stay in full quality.
      try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .duckOthers, .allowBluetoothA2DP])
      try session.setActive(true)
      let recognizer = try Self.recognizer(hints: hints, heard: heard, ended: ended)
      made = recognizer
      let engine = AVAudioEngine()
      self.engine = engine
      let mic = engine.inputNode
      let format = mic.outputFormat(forBus: 0)
      guard format.sampleRate > 0, format.channelCount > 0 else { throw FeedbackError(message: "No microphone to listen with.") }
      mic.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(recognizer) { [weak self] level in
        Task { @MainActor in self?.meter(level, me) }
      })
      engine.prepare()
      try engine.start()
      self.recognizer = recognizer
      interruptions = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
        let kind = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
        // A call or an alarm ends listening, keeping what was already said.
        if kind == .began { MainActor.assumeIsolated { self?.stop() } }
      }
      UIApplication.shared.isIdleTimerDisabled = true
      listening = true
    } catch {
      Self.log.error("Couldn’t start listening: \(error.localizedDescription, privacy: .public)")
      made?.cancel()
      teardown()
    }
  }

  /// What the microphone's tap does with each buffer, on the audio thread: hands it on, and says how loud it was.
  nonisolated private static func tap(_ recognizer: any Recognizer, level: @escaping @Sendable (Double) -> Void) -> AVAudioNodeTapBlock {
    { buffer, _ in
      recognizer.feed(buffer)
      level(Self.level(buffer))
    }
  }

  /// Stops listening; the last words still on their way come in, unless the field was edited since.
  func stop() {
    guard listening else { return }
    listening = false
    endAudio()
    recognizer?.finish()
  }

  /// Stops and drops anything still on its way, as when what's in the field is sent.
  func cancel() {
    round += 1
    listening = false
    recognizer?.cancel()
    teardown()
  }

  private func heard(_ spoken: String, _ me: Int) {
    guard me == round, let text else { return }
    // Edited by hand after stopping: their edit wins over the last words.
    if !listening, text.wrappedValue != wrote { return cancel() }
    let said = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
    let next = said.isEmpty ? before : before.isEmpty || before.hasSuffix(" ") || before.hasSuffix("\n") ? before + said : before + " " + said
    wrote = next
    text.wrappedValue = next
  }

  private func ended(_ me: Int) {
    guard me == round else { return }
    listening = false
    teardown()
  }

  /// Loudness into the waveform, a bar every 50ms, each the loudest moment since the one before.
  private func meter(_ level: Double, _ me: Int) {
    guard me == round, listening else { return }
    loudest = max(loudest, level)
    let now = ProcessInfo.processInfo.systemUptime
    guard now - lastLevelAt >= 0.05 else { return }
    lastLevelAt = now
    levels = Array(levels.dropFirst()) + [loudest]
    loudest = 0
  }

  private func endAudio() {
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
    if let interruptions { NotificationCenter.default.removeObserver(interruptions) }
    interruptions = nil
    UIApplication.shared.isIdleTimerDisabled = false
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func teardown() {
    endAudio()
    recognizer = nil
  }

  /// Asked only when someone taps the mic, never before.
  private static func allowed() async -> Bool {
    guard await AVAudioApplication.requestRecordPermission() else { return false }
    if modern { return true }
    let status = await withCheckedContinuation { done in SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0) } }
    return status == .authorized
  }

  private static func recognizer(hints: [String], heard: @escaping @Sendable (String) -> Void, ended: @escaping @Sendable () -> Void) throws -> any Recognizer {
    #if compiler(>=6.2)
      if #available(iOS 26.0, *), modern { return Analyzer(hints: hints, heard: heard, ended: ended) }
    #endif
    return try Legacy(hints: hints, heard: heard, ended: ended)
  }

  /// A buffer's loudness, speech's range (-52 to -12 dB) as 0 to 1.
  nonisolated private static func level(_ buffer: AVAudioPCMBuffer) -> Double {
    guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
    var sum: Float = 0
    for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
    let db = 20 * log10(max(sqrt(sum / Float(buffer.frameLength)), 1e-5))
    return Double(max(0, min(1, (db + 52) / 40)))
  }
}

/// Where the microphone's audio goes, and what's been said comes back from: all of it so far, each time.
private protocol Recognizer: AnyObject, Sendable {
  /// From the audio thread.
  func feed(_ buffer: AVAudioPCMBuffer)
  /// Keeps what was said, to the last word, then ends.
  func finish()
  func cancel()
}

/// SFSpeechRecognizer, on the phone when it can, so there's no minute limit; through Apple's servers when the phone's
/// own model won't start (not downloaded yet), rather than not at all.
private final class Legacy: Recognizer, @unchecked Sendable {
  private let lock = NSLock()
  private let recognizer: SFSpeechRecognizer
  private let hints: [String]
  private let heard: @Sendable (String) -> Void
  private let ended: @Sendable () -> Void
  private var request = SFSpeechAudioBufferRecognitionRequest()
  private var task: SFSpeechRecognitionTask?
  private var any = false
  private var over = false
  /// What earlier stretches said: after a pause it can start over with only the new words.
  private var settled = ""
  private var current = ""
  private var paused = false

  init(hints: [String], heard: @escaping @Sendable (String) -> Void, ended: @escaping @Sendable () -> Void) throws {
    guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { throw FeedbackError(message: "This iPhone can’t turn speech into words.") }
    (self.recognizer, self.hints, self.heard, self.ended) = (recognizer, hints, heard, ended)
    begin(onDevice: recognizer.supportsOnDeviceRecognition)
  }

  private func begin(onDevice: Bool) {
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = onDevice
    request.addsPunctuation = true
    request.taskHint = .dictation
    request.contextualStrings = hints
    lock.withLock { self.request = request }
    task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let self else { return }
      if let result { self.hear(result) }
      guard error != nil || result?.isFinal == true else { return }
      let retry = self.lock.withLock { error != nil && onDevice && !self.any && !self.over }
      if retry { return self.begin(onDevice: false) }
      if let error { Dictation.log.error("Stopped hearing: \(error.localizedDescription, privacy: .public)") }
      self.ended()
    }
  }

  private func hear(_ result: SFSpeechRecognitionResult) {
    let text = result.bestTranscription.formattedString
    let spoken: String = lock.withLock {
      any = true
      if paused, !text.hasPrefix(current) { settled = [settled, current].filter { !$0.isEmpty }.joined(separator: " ") }
      paused = result.speechRecognitionMetadata != nil
      current = text
      return [settled, text].filter { !$0.isEmpty }.joined(separator: " ")
    }
    heard(spoken)
  }

  func feed(_ buffer: AVAudioPCMBuffer) { lock.withLock { request }.append(buffer) }
  func finish() { lock.withLock { over = true; return request }.endAudio() }
  func cancel() {
    lock.withLock { over = true }
    task?.cancel()
  }
}

#if compiler(>=6.2)
  /// Apple's SpeechAnalyzer: the microphone's audio converted to what it listens in, held until it's ready.
  @available(iOS 26.0, *)
  private final class Analyzer: Recognizer, @unchecked Sendable {
    private let lock = NSLock()
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    /// What the microphone heard before the analyzer was ready (a first use downloads its model).
    private var waiting: [AVAudioPCMBuffer] = []
    private var analyzer: SpeechAnalyzer?
    private var started = false
    private var finishing = false
    private var work: Task<Void, Never>?

    init(hints: [String], heard: @escaping @Sendable (String) -> Void, ended: @escaping @Sendable () -> Void) {
      let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
      self.input = input
      work = Task { [weak self] in
        do {
          guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else { throw CancellationError() }
          let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
          if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await install.downloadAndInstall() }
          guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw CancellationError() }
          let analyzer = SpeechAnalyzer(modules: [transcriber])
          if !hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try? await analyzer.setContext(context)
          }
          guard let self, !Task.isCancelled else { return }
          self.ready(format, analyzer)
          let results = Task {
            // Each stretch settles in turn; what's still being heard follows the settled ones.
            var settled = ""
            for try await result in transcriber.results {
              let said = String(result.text.characters)
              if result.isFinal { settled += said }
              heard(result.isFinal ? settled : settled + said)
            }
          }
          try await analyzer.start(inputSequence: stream)
          if self.lock.withLock({ self.started = true; return self.finishing }) { try await analyzer.finalizeAndFinishThroughEndOfInput() }
          try await results.value
        } catch {
          Dictation.log.error("Stopped hearing: \(error.localizedDescription, privacy: .public)")
        }
        ended()
      }
    }

    private func ready(_ format: AVAudioFormat, _ analyzer: SpeechAnalyzer) {
      lock.withLock {
        self.format = format
        self.analyzer = analyzer
        for buffer in waiting { if let converted = convert(buffer, to: format) { input.yield(AnalyzerInput(buffer: converted)) } }
        waiting = []
        if finishing { input.finish() }
      }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
      lock.withLock {
        guard !finishing else { return }
        if let format {
          if let converted = convert(buffer, to: format) { input.yield(AnalyzerInput(buffer: converted)) }
        } else if waiting.count < 500, let copy = Self.copy(buffer) {
          waiting.append(copy)
        }
      }
    }

    func finish() {
      let analyzer: SpeechAnalyzer? = lock.withLock {
        finishing = true
        if format != nil { input.finish() }
        return started ? self.analyzer : nil
      }
      if let analyzer { Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() } }
    }

    func cancel() {
      let analyzer: SpeechAnalyzer? = lock.withLock {
        finishing = true
        input.finish()
        return self.analyzer
      }
      work?.cancel()
      if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
      if buffer.format == format { return Self.copy(buffer) }
      if converter?.inputFormat != buffer.format {
        converter = AVAudioConverter(from: buffer.format, to: format)
        converter?.primeMethod = .none
      }
      guard let converter else { return nil }
      let frames = AVAudioFrameCount((Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate).rounded(.up))
      guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, 1)) else { return nil }
      var fed = false
      var error: NSError?
      converter.convert(to: out, error: &error) { _, status in
        if fed { status.pointee = .noDataNow; return nil }
        fed = true
        status.pointee = .haveData
        return buffer
      }
      return error == nil ? out : nil
    }

    /// The tap reuses its buffers, so one kept for later is copied.
    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
      guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
      copy.frameLength = buffer.frameLength
      let from = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
      let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
      for (a, b) in zip(from, to) {
        if let source = a.mData, let target = b.mData { memcpy(target, source, Int(min(a.mDataByteSize, b.mDataByteSize))) }
      }
      return copy
    }
  }
#endif
#endif

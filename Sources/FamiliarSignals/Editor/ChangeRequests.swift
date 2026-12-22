#if canImport(UIKit)
import PencilKit
import SwiftUI
import UIKit

/// Asking for a change to the app from inside it, an ask: take a screenshot, and the editor opens on it to draw on and
/// say what to change. Feedback in words from the app's own text, in any shape, goes through FeedbackClient. It goes to Familiar, where an agent takes it on; the request says when it's done, or
/// what the agent asks, which you answer from it. Only keys and accounts Familiar allows see any of it. Mirrors src/react.tsx.
///
///     ChangeRequests.shared.configure(backend: server, appName: "Pantry", style: FeedbackStyle(accent: .brown))
///     ChangeRequests.shared.start()
///     Task { await ChangeRequests.shared.refresh() }
@MainActor @Observable public final class ChangeRequests {
  public static let shared = ChangeRequests()
  @ObservationIgnored public private(set) var backend: (any FeedbackBackend)?
  /// The module the server's functions are exported from, like `changeRequests` for `changeRequests:send`.
  @ObservationIgnored public private(set) var module = "changeRequests"
  /// The app's name, for the list before there are any asks.
  @ObservationIgnored public private(set) var appName = "the app"
  @ObservationIgnored public private(set) var style = FeedbackStyle()
  /// Called once a request from the editor has gone, so the app can count it.
  @ObservationIgnored public var onSent: (@MainActor () -> Void)?
  /// A note about the app's own state, for the agent: read once when the screenshot is taken, so it describes that
  /// moment, and sent with the request as `context.state`, up to 2000 characters. Nil or empty sends none.
  @ObservationIgnored public var state: (@MainActor () -> String?)?
  public private(set) var enabled = false
  public private(set) var sent: [Sent] = []
  /// Whether the list has come back once, so an empty one isn't shown while it loads.
  public private(set) var loaded = false
  @ObservationIgnored private var observing = false
  @ObservationIgnored private var floating: UIWindow?

  public struct Sent: Decodable, Identifiable, Hashable, Sendable {
    public var id: String
    public var at: Double
    public var note: String
    public var status: String
    public var reply: String?
    /// What the agent and you said about it, in order.
    public var messages: [Message]?
    /// Width over height, for a screenshot from the website; one from the phone is the phone's shape.
    public var aspect: Double?
    /// The drawn-on screenshot; none for an ask in words alone.
    public var image: String?
    public init(id: String, at: Double, note: String, status: String, reply: String? = nil, messages: [Message]? = nil, aspect: Double? = nil, image: String? = nil) {
      (self.id, self.at, self.note, self.status, self.reply, self.messages, self.aspect, self.image) = (id, at, note, status, reply, messages, aspect, image)
    }
  }
  public struct Message: Decodable, Hashable, Sendable {
    public var from: String
    public var text: String
    public var at: Double
  }

  /// Where requests go, what the app is called, and how it looks. Call once, before start().
  public func configure(backend: any FeedbackBackend, module: String = "changeRequests", appName: String, style: FeedbackStyle = FeedbackStyle()) {
    self.backend = backend
    self.module = module
    self.appName = appName
    self.style = style
  }

  private var signedIn: Bool { backend?.signedIn ?? false }
  private func query<T: Decodable>(_ name: String, _ args: some Encodable = NoArgs()) async throws -> T {
    guard let backend else { throw FeedbackError(message: "Change requests aren’t set up.") }
    return try await backend.query("\(module):\(name)", args)
  }
  private func mutation<T: Decodable>(_ name: String, _ args: some Encodable = NoArgs()) async throws -> T {
    guard let backend else { throw FeedbackError(message: "Change requests aren’t set up.") }
    return try await backend.mutation("\(module):\(name)", args)
  }

  /// Listens for screenshots, once.
  public func start() {
    guard !observing else { return }
    observing = true
    NotificationCenter.default.addObserver(forName: UIApplication.userDidTakeScreenshotNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { ChangeRequests.shared.tookScreenshot() }
    }
  }

  /// Whether this account can send requests.
  public func refresh() async {
    guard signedIn else { enabled = false; return }
    guard let on: Bool = try? await query("enabled") else { return }
    let first = on && !enabled
    enabled = on
    if first {
      await load()
      #if DEBUG
        // simctl screenshots don't post the notification, so --screenshot posts it once enabled.
        if ProcessInfo.processInfo.arguments.contains("--screenshot") {
          try? await Task.sleep(for: .seconds(2))
          NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: nil)
        }
        // --change-requests opens the list, as if from the editor.
        if ProcessInfo.processInfo.arguments.contains("--change-requests"), let window {
          try? await Task.sleep(for: .seconds(2))
          showList(over: window)
        }
        // --sent shows word of a sent request, and keeps it up.
        if ProcessInfo.processInfo.arguments.contains("--sent") {
          try? await Task.sleep(for: .seconds(2))
          confirmSent()
        }
      #endif
    }
  }

  public func load() async {
    guard enabled, let mine: [Sent] = try? await query("mine") else { return }
    sent = mine
    loaded = true
  }

  /// Takes a request off the list; one the agent hasn't finished is closed.
  public func remove(_ id: String) async {
    struct Args: Encodable { var id: String }
    withAnimation { sent.removeAll { $0.id == id } }
    let _: Ignored? = try? await mutation("dismiss", Args(id: id))
    await load()
  }

  /// Answers the agent's question, or says more about one that failed, which puts it back in line.
  public func answer(_ id: String, _ text: String) async throws {
    struct Args: Encodable { var id: String; var text: String }
    let _: Ignored? = try await mutation("answer", Args(id: id, text: text))
    await load()
  }

  // MARK: Screenshots

  private var window: UIWindow? {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)
  }

  /// Draws the app as it is now, which is what the screenshot shows, and opens the editor on it.
  private func tookScreenshot() {
    guard enabled, signedIn, let window else { return }
    // A screenshot while the editor is up is of the editor, or of your asks over it; leave it be.
    guard !(window.rootViewController.map(Self.presented)?.contains { $0 is EditorHost } ?? false) else { return }
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
    }
    draft(image, screen: Self.screen(window), state: state?(), over: window)
  }

  /// What's presented from a controller, outermost first, up to what's on top.
  private static func presented(from root: UIViewController) -> [UIViewController] {
    var chain = [root]
    while let next = chain.last?.presentedViewController, !next.isBeingDismissed { chain.append(next) }
    return chain
  }

  /// Your asks, in a sheet over whatever is showing.
  public func showList(over window: UIWindow) {
    guard let top = window.rootViewController.flatMap({ Self.presented(from: $0).last }) else { return }
    let host = UIHostingController(rootView: NavigationStack { ChangeRequestsView() }.tint(style.accent))
    host.sheetPresentationController?.prefersGrabberVisible = true
    host.sheetPresentationController?.preferredCornerRadius = 28
    top.present(host, animated: true)
  }

  /// Says a request went, in the same place, for a moment.
  public func confirmSent() {
    guard let window else { return }
    float(over: window, touches: false) { SentChip(close: $0) }
  }

  /// Puts a chip in its own window, centered above the tab bar.
  private func float(over window: UIWindow, touches: Bool = true, _ chip: (@escaping () -> Void) -> some View) {
    guard let scene = window.windowScene else { return }
    let float = UIWindow(windowScene: scene)
    let close = { [weak self, weak float] in
      float?.isHidden = true
      if let self, self.floating === float { self.floating = nil }
    }
    let bar = Self.tabBar(in: window).map { $0.convert($0.bounds, to: window).minY }
    let bottom = bar ?? window.bounds.maxY - window.safeAreaInsets.bottom
    // Room around the chip for its shadow and for sliding in.
    let room: CGFloat = 16
    let host = UIHostingController(rootView: chip(close).padding(room))
    host.safeAreaRegions = []
    host.view.backgroundColor = .clear
    let size = host.sizeThatFits(in: CGSize(width: window.bounds.width, height: 80))
    float.frame = CGRect(x: (window.bounds.width - size.width) / 2, y: bottom - 12 + room - size.height, width: size.width, height: size.height)
    float.windowLevel = .alert
    float.rootViewController = host
    float.isUserInteractionEnabled = touches
    float.isHidden = false
    floating?.isHidden = true
    floating = float
  }

  private static func tabBar(in view: UIView) -> UITabBar? {
    if let bar = view as? UITabBar, !bar.isHidden, bar.window != nil { return bar }
    return view.subviews.lazy.compactMap { tabBar(in: $0) }.first
  }

  /// Opens the editor over whatever is showing, sheets included.
  private func draft(_ image: UIImage, screen: String, state: String?, over window: UIWindow) {
    guard let top = window.rootViewController.flatMap({ Self.presented(from: $0).last }) else { return }
    var host: UIViewController?
    // Word that it went waits until the editor is gone, so the tab bar it sits above is back in the window.
    let editor = RequestEditor(
      screenshot: image, screen: screen, state: state, close: { host?.dismiss(animated: true) },
      sent: { host?.dismiss(animated: true) { ChangeRequests.shared.confirmSent() } },
      list: { [weak window] in if let window { ChangeRequests.shared.showList(over: window) } })
    host = EditorHost(rootView: editor)
    host?.modalPresentationStyle = .fullScreen
    if let host { top.present(host, animated: true) }
  }

  /// The titles of what's showing, outermost first, such as “Recipes › Tomato soup”.
  public static func screen(_ window: UIWindow) -> String {
    var titles: [String] = []
    func collect(_ controller: UIViewController) {
      if let tabs = controller as? UITabBarController, let title = tabs.selectedViewController?.tabBarItem.title { titles.append(title) }
      if let nav = controller as? UINavigationController {
        titles += nav.viewControllers.compactMap { $0.navigationItem.title ?? $0.title }
      }
      controller.children.forEach(collect)
    }
    var controller = window.rootViewController
    while let current = controller {
      collect(current)
      controller = current.presentedViewController
    }
    var seen = Set<String>()
    return titles.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " › ")
  }

  // MARK: Sending

  struct Context: Encodable { var screen: String?; var version: String?; var device: String; var system: String; var via: String?; var state: String? }
  struct SendArgs: Encodable { var note: String; var storageId: String?; var context: Context; var from: String? }

  /// A drawn-on screenshot and what to change, from the editor.
  public func send(_ image: UIImage, note: String, screen: String, state: String? = nil) async throws {
    struct Upload: Decodable { var storageId: String }
    guard let data = image.jpegData(compressionQuality: 0.8) else { throw FeedbackError(message: "Couldn’t save the screenshot.") }
    let address: String = try await mutation("uploadURL")
    guard let target = URL(string: address) else { throw FeedbackError(message: "The server had a problem. Try again.") }
    var request = URLRequest(url: target)
    request.httpMethod = "POST"
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    let (body, response) = try await Network.upload(for: request, from: data)
    guard (response as? HTTPURLResponse)?.statusCode == 200, let upload = try? JSONDecoder().decode(Upload.self, from: body)
    else { throw FeedbackError(message: "The screenshot didn’t upload. Try again.") }
    let _: Ignored? = try await mutation("send", Self.sendArgs(note: note, storageId: upload.storageId, screen: screen, state: state))
    onSent?()
    await load()
  }

  /// What `send` carries: the note, the screenshot if there is one, who said it, where it was sent from, and what the
  /// app said of its state.
  static func sendArgs(note: String, storageId: String?, screen: String, from: String? = nil, via: String? = nil, state: String? = nil) -> SendArgs {
    let info = Bundle.main.infoDictionary
    let version = (info?["CFBundleShortVersionString"] as? String).map { "\($0) (\(info?["CFBundleVersion"] as? String ?? "?"))" }
    let context = Context(
      screen: screen.isEmpty ? nil : screen, version: version, device: UIDevice.current.model,
      system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)", via: via?.isEmpty == false ? via : nil,
      state: state.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000)) }.flatMap { $0.isEmpty ? nil : $0 })
    let who = from?.trimmingCharacters(in: .whitespacesAndNewlines)
    return SendArgs(note: note, storageId: storageId, context: context, from: who?.isEmpty == false ? who : nil)
  }
}

/// A quiet chip floating above the tab bar: word that an ask went, like Familiar's toasts.
/// It slides up as it arrives and back down as it goes.
private struct FloatingChip<Content: View>: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  /// How long it stays, unless it's put away first.
  let shown: Double
  let close: () -> Void
  @ViewBuilder let content: (_ leave: @escaping () -> Void) -> Content
  @State private var here = false
  @State private var drag: CGFloat = 0
  var body: some View {
    content(leave).font(style.type(16)).foregroundStyle(style.ink).frame(height: 44)
      .background(style.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(style.line, lineWidth: 1))
      .agua(shadow: true)
      .offset(y: (here ? 0 : 14) + max(0, drag)).opacity(here ? 1 - min(1, max(0, drag) / 40) : 0)
      .gesture(DragGesture(minimumDistance: 6).onChanged { drag = $0.translation.height }.onEnded { value in
        if value.translation.height > 16 || value.predictedEndTranslation.height > 40 { leave() } else { withAnimation(FeedbackStyle.settle) { drag = 0 } }
      })
      .task {
        withAnimation(FeedbackStyle.motion(FeedbackStyle.settle)) { here = true }
        try? await Task.sleep(for: .seconds(shown))
        if !Task.isCancelled { leave() }
      }
  }
  private func leave() {
    guard here else { return }
    withAnimation(FeedbackStyle.motion(.easeIn(duration: 0.18))) { here = false } completion: { close() }
  }
}

/// The editor, told apart so a screenshot of it doesn't open another.
private final class EditorHost: UIHostingController<RequestEditor> {}

/// Word that an ask went to the agent.
private struct SentChip: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let close: () -> Void
  var body: some View {
    #if DEBUG
      let shown = ProcessInfo.processInfo.arguments.contains("--sent") ? 30.0 : 2
    #else
      let shown = 2.0
    #endif
    FloatingChip(shown: shown, close: close) { _ in
      HStack(spacing: 10) {
        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(style.surface)
          .frame(width: 20, height: 20).background(style.accent, in: Circle())
        Text("Sent")
      }.padding(.leading, 12).padding(.trailing, 16)
    }.sensoryFeedback(.success, trigger: arrived).onAppear { arrived = true }
  }
  @State private var arrived = false
}

/// The screenshot to draw on, nearly the whole screen, and what should change, in a bar like a message's.
struct RequestEditor: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let screenshot: UIImage
  let screen: String
  /// What the app said of its state when the screenshot was taken.
  let state: String?
  let close: () -> Void
  /// Closes it once the ask has gone.
  let sent: () -> Void
  /// Opens your asks over it.
  let list: () -> Void
  @State private var drawing = PKDrawing()
  @State private var note = ""
  @State private var sending = false
  @State private var problem: String?
  /// Whether a stroke has started, which puts the hint away for good.
  @State private var drew = false
  @FocusState private var typing: Bool

  var body: some View {
    VStack(spacing: 0) {
      // Glyphs sit on the 20pt margin; their 40pt targets reach past it.
      controls.padding(.horizontal, 10).padding(.bottom, 8)
      GeometryReader { g in
        // Drawn on at the screenshot's own size and scaled to fit, so strokes stay put when the keyboard shrinks it.
        let size = screenshot.size
        let scale = size.width > 0 && size.height > 0 ? min(g.size.width / size.width, g.size.height / size.height) : 1
        // Close to the phone's own corners, at whatever size it's shown.
        let corner = 44 * scale
        ZStack {
          Image(uiImage: screenshot).resizable()
          Sketch(drawing: $drawing) {
            typing = false
            withAnimation(.easeOut(duration: 0.3)) { drew = true }
          }
        }.frame(width: size.width, height: size.height).scaleEffect(scale)
          .frame(width: size.width * scale, height: size.height * scale)
          .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
          .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(style.line, lineWidth: 1))
          .agua(shadow: true)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }.padding(.horizontal, 28).padding(.top, 4).padding(.bottom, 16)
      ComposeBar(placeholder: "What should change?", text: $note, sending: sending, problem: problem, typing: $typing) {
        Task { await send() }
      }.padding(.horizontal, 16).padding(.bottom, 8)
    }.background(style.wash.ignoresSafeArea()).foregroundStyle(style.ink).tint(style.accent)
      .onAppear { typing = false }
  }

  /// Cancel and your asks at the left; undo and clear, dim until there's something drawn, at the right; a hint between,
  /// until there's a stroke.
  private var controls: some View {
    HStack(spacing: 4) {
      IconButton(symbol: "xmark", label: "Cancel", action: close)
      IconButton(symbol: "tray", label: "Your asks", action: list)
      Spacer()
      Group {
        IconButton(symbol: "arrow.uturn.backward", label: "Undo") { drawing = PKDrawing(strokes: drawing.strokes.dropLast()) }
        IconButton(symbol: "eraser", label: "Clear") { drawing = PKDrawing() }
      }.opacity(drawing.strokes.isEmpty ? 0.45 : 1).disabled(drawing.strokes.isEmpty)
    }.overlay {
      if !drew {
        Text("Draw to point at it").font(style.type(14)).foregroundStyle(style.muted)
          .allowsHitTesting(false).transition(.opacity)
      }
    }
  }

  private func send() async {
    guard !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sending else { return }
    sending = true
    problem = nil
    do {
      try await ChangeRequests.shared.send(composite(), note: note, screen: screen, state: state)
      sent()
    } catch {
      problem = error.localizedDescription
    }
    sending = false
  }

  /// The screenshot with the drawing on it, at the screenshot's size.
  private func composite() -> UIImage {
    let size = screenshot.size
    let format = UIGraphicsImageRendererFormat()
    format.scale = min(screenshot.scale, 2)
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      screenshot.draw(in: CGRect(origin: .zero, size: size))
      drawing.image(from: CGRect(origin: .zero, size: size), scale: format.scale).draw(in: CGRect(origin: .zero, size: size))
    }
  }
}

/// Drawing with a finger in Familiar's red, which shows on light and dark alike, over the screenshot.
private struct Sketch: UIViewRepresentable {
  @Binding var drawing: PKDrawing
  /// Called as a stroke starts, so drawing puts the keyboard away.
  var began: () -> Void = {}
  func makeUIView(context: Context) -> PKCanvasView {
    let view = PKCanvasView()
    view.drawingPolicy = .anyInput
    view.tool = PKInkingTool(.pen, color: UIColor(displayP3Red: 0.90, green: 0.14, blue: 0.17, alpha: 1), width: 13)
    view.backgroundColor = .clear
    view.isOpaque = false
    view.overrideUserInterfaceStyle = .light
    view.delegate = context.coordinator
    return view
  }
  func updateUIView(_ view: PKCanvasView, context: Context) {
    if view.drawing != drawing { view.drawing = drawing }
  }
  func makeCoordinator() -> Coordinator { Coordinator(drawing: $drawing, began: began) }
  final class Coordinator: NSObject, PKCanvasViewDelegate {
    var drawing: Binding<PKDrawing>
    let began: () -> Void
    init(drawing: Binding<PKDrawing>, began: @escaping () -> Void) {
      self.drawing = drawing
      self.began = began
    }
    func canvasViewDidBeginUsingTool(_ view: PKCanvasView) { began() }
    func canvasViewDrawingDidChange(_ view: PKCanvasView) {
      if drawing.wrappedValue != view.drawing { drawing.wrappedValue = view.drawing }
    }
  }
}

/// Your requests, those the agent is on above those it's finished, each with its screenshot. Tap one for the whole of
/// it; swipe one away to remove it.
public struct ChangeRequestsView: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  var requests = ChangeRequests.shared
  public init() {}
  @State private var open: ChangeRequests.Sent?

  public var body: some View {
    #if DEBUG
      // --no-requests shows the list as it is before any, for screenshots.
      let sent = ProcessInfo.processInfo.arguments.contains("--no-requests") ? [] : requests.sent
    #else
      let sent = requests.sent
    #endif
    let (going, finished) = Self.split(sent)
    List {
      if !going.isEmpty { section("In progress", going, top: 12) }
      if !finished.isEmpty { section("Done", finished, top: going.isEmpty ? 12 : 28) }
    }.listStyle(.plain).listSectionSpacing(0).scrollContentBackground(.hidden).environment(\.defaultMinListHeaderHeight, 0)
      .overlay { if requests.loaded && sent.isEmpty { empty } }
      .background(style.paper).navigationTitle("Asks").navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(style.paper, for: .navigationBar)
      .toolbar(.visible, for: .navigationBar)
      .navigationDestination(item: $open) { ChangeRequestDetail(id: $0.id, fallback: $0) }
      .task { await requests.load() }
      .refreshable { await requests.load() }
  }

  private func section(_ title: String, _ rows: [ChangeRequests.Sent], top: CGFloat) -> some View {
    Section {
      ForEach(rows) { request in
        Button { open = request } label: { ChangeRequestRow(request: request) }.buttonStyle(PressStyle(scale: 0.992))
          .listRowBackground(style.paper).listRowSeparatorTint(style.line)
          .listRowSeparator(.hidden, edges: request.id == rows.first?.id ? .top : [])
          .listRowSeparator(.hidden, edges: request.id == rows.last?.id ? .bottom : [])
          .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
          .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
          .swipeActions {
            Button(role: .destructive) { Task { await requests.remove(request.id) } } label: {
              Text(Self.finished(request.status) ? "Remove" : "Cancel")
            }.tint(style.danger)
          }
      }
    } header: {
      Text(title).font(style.type(14)).foregroundStyle(style.muted).textCase(nil)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, top).padding(.bottom, 2)
        .background(style.paper).listRowInsets(EdgeInsets())
    }
  }

  private var empty: some View {
    VStack(spacing: 4) {
      Text("No asks yet").font(style.type(16, bold: true)).foregroundStyle(style.ink)
      Text("Take a screenshot in \(requests.appName) to ask for a change.").font(style.type(14)).foregroundStyle(style.muted)
    }.multilineTextAlignment(.center).padding(.horizontal, 40)
  }

  /// Those the agent is still on, then those it's finished, each newest first as they come.
  public static func split(_ sent: [ChangeRequests.Sent]) -> (going: [ChangeRequests.Sent], finished: [ChangeRequests.Sent]) {
    (sent.filter { !finished($0.status) }, sent.filter { finished($0.status) })
  }
  @MainActor static func color(_ status: String) -> Color {
    let style = ChangeRequests.shared.style
    return switch status {
    case "working", "building": style.working
    case "replied", "done": style.success
    case "failed": style.danger
    default: style.idle
    }
  }
  /// Whether the agent is done with it; removing one that isn't also stops it.
  public static func finished(_ status: String) -> Bool { ["replied", "done", "failed", "closed"].contains(status) }
  public static func label(_ status: String) -> String {
    switch status {
    case "sending": "Sending"
    case "open": "Waiting"
    case "working": "Working"
    case "building": "Building"
    case "replied": "Replied"
    case "done": "Done"
    case "failed": "Failed"
    default: "Closed"
    }
  }
}

/// The screenshot at the left, then the note, and under it where it stands and when.
private struct ChangeRequestRow: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let request: ChangeRequests.Sent
  var body: some View {
    HStack(spacing: 14) {
      ChangeRequestShot(image: request.image).frame(width: 40, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(style.line, lineWidth: 1))
      VStack(alignment: .leading, spacing: 2) {
        Text(request.note).font(style.type(16)).foregroundStyle(style.ink).lineLimit(1)
        ChangeRequestStatus(request: request)
      }.alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }.padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 80, alignment: .leading).contentShape(Rectangle())
  }
}

/// A dot in the status's color, a word for it, and how long ago it was sent.
private struct ChangeRequestStatus: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let request: ChangeRequests.Sent
  var body: some View {
    HStack(spacing: 6) {
      Circle().fill(ChangeRequestsView.color(request.status)).frame(width: 6, height: 6)
      Text(ChangeRequestsView.label(request.status))
      Text(Date(timeIntervalSince1970: request.at / 1000), format: .relative(presentation: .named))
    }.font(style.type(14)).foregroundStyle(style.muted).lineLimit(1)
  }
}

/// The drawn-on screenshot, top first, on a wash until it arrives; an ask in words alone shows a speech bubble.
private struct ChangeRequestShot: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let image: String?
  var body: some View {
    ZStack(alignment: .top) {
      style.wash
      if image == nil {
        Image(systemName: "text.bubble").font(.system(size: 15)).foregroundStyle(style.muted)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      if let url = image.flatMap(URL.init(string:)) {
        GeometryReader { g in
          AsyncImage(url: url) { image in image.resizable().aspectRatio(contentMode: .fill) } placeholder: { Color.clear }
            .frame(width: g.size.width, height: g.size.height, alignment: .top).clipped()
        }
      }
    }
  }
}

/// One request in full: the screenshot, the note, where it stands, and what the agent and you said. When the agent asked
/// something, or it failed, a field at the bottom answers, which puts it back in line.
private struct ChangeRequestDetail: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let id: String
  let fallback: ChangeRequests.Sent
  var requests = ChangeRequests.shared
  private var request: ChangeRequests.Sent { requests.sent.first { $0.id == id } ?? fallback }
  /// What was said, or for a request from before the thread, the agent's one reply.
  private var thread: [ChangeRequests.Message] {
    if let messages = request.messages, !messages.isEmpty { return messages }
    return request.reply.map { [ChangeRequests.Message(from: "claude", text: $0, at: request.at)] } ?? []
  }
  private var answerable: Bool { request.status == "replied" || request.status == "failed" }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        if request.image != nil {
          ChangeRequestShot(image: request.image).aspectRatio(request.aspect ?? 1206 / 2622, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 360)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(style.line, lineWidth: 1))
            .agua(shadow: false)
            .frame(maxWidth: .infinity)
        }
        Text(request.note).font(style.type(20)).foregroundStyle(style.ink).padding(.top, request.image != nil ? 28 : 8)
        ChangeRequestStatus(request: request).padding(.top, 8)
        ForEach(Array(thread.enumerated()), id: \.offset) { _, message in
          VStack(alignment: .leading, spacing: 4) {
            Text(message.from == "claude" ? "Agent" : "You").font(style.type(14, bold: true)).foregroundStyle(style.muted)
            Text(message.text).font(style.type(16)).foregroundStyle(style.ink)
          }.padding(.top, 24)
        }
      }.textSelection(.enabled).padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 40)
    }.scrollDismissesKeyboard(.interactively)
      .safeAreaInset(edge: .bottom) {
        if answerable {
          ComposeField(placeholder: request.status == "failed" ? "Tell the agent more to try again" : "Answer the agent") { try await requests.answer(id, $0) }
            .padding(.horizontal, 16).padding(.vertical, 8).background(style.paper)
        }
      }
      .background(style.paper).navigationBarTitleDisplayMode(.inline).toolbar(.visible, for: .navigationBar)
      .toolbarBackground(style.paper, for: .navigationBar).tint(style.accent)
  }
}

/// The answer field, as in the editor; it clears once what was written has gone.
private struct ComposeField: View {
  let placeholder: String
  let send: (String) async throws -> Void
  @State private var draft = ""
  @State private var sending = false
  @State private var problem: String?
  @FocusState private var typing: Bool

  var body: some View {
    ComposeBar(placeholder: placeholder, text: $draft, sending: sending, problem: problem, typing: $typing) {
      Task { await submit() }
    }
  }

  private func submit() async {
    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sending else { return }
    sending = true
    problem = nil
    do {
      try await send(draft)
      draft = ""
      typing = false
    } catch {
      problem = error.localizedDescription
    }
    sending = false
  }
}

/// Familiar's composer: one growing field in a white pill with a hairline and a soft shadow, the mic and the black send
/// button inside it at the right. The send button shows once there's something to send. While listening, a red
/// waveform runs along the bottom with the stop button, under what's been said so far.
struct ComposeBar: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let placeholder: String
  @Binding var text: String
  let sending: Bool
  let problem: String?
  var typing: FocusState<Bool>.Binding
  let send: () -> Void
  @State private var voice = Dictation()
  private let speaks = Dictation.available
  private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let problem { Text(problem).font(style.type(14)).foregroundStyle(style.danger).padding(.horizontal, 16) }
      VStack(spacing: 0) {
        if !voice.listening || !empty { field }
        if voice.listening {
          HStack(spacing: 0) {
            Waveform(levels: voice.levels, color: style.danger).frame(height: 40).padding(.leading, 12).padding(.trailing, 8)
            MicButton(listening: true) { voice.stop() }
          }.transition(.opacity)
        }
      }.padding(4).frame(minHeight: 50)
        .background(style.surface, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 25, style: .continuous).strokeBorder(style.line, lineWidth: 1))
        .agua(shadow: false)
        .animation(FeedbackStyle.motion(FeedbackStyle.settle), value: voice.listening)
        .animation(FeedbackStyle.motion(.easeOut(duration: 0.14)), value: empty)
    }.onDisappear { voice.cancel() }
      .alert("Microphone access needed", isPresented: $voice.denied) {
        Button("Cancel", role: .cancel) {}
        Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
      } message: {
        Text("Allow the microphone and speech recognition in Settings to talk instead of typing.")
      }
  }

  private var field: some View {
    HStack(alignment: .bottom, spacing: 4) {
      TextField(voice.listening ? "Listening…" : placeholder, text: $text, axis: .vertical)
        .font(style.type(16)).lineLimit(1...6).focused(typing).tint(style.ink)
        .padding(.leading, 12).padding(.vertical, 9).frame(minHeight: 40)
      if speaks && !voice.listening && (empty || typing.wrappedValue) {
        MicButton(listening: false) { voice.toggle($text, hints: [ChangeRequests.shared.appName]) }.transition(.opacity)
      }
      if (!empty && !voice.listening) || sending {
        Button {
          voice.cancel()
          send()
        } label: {
          ZStack {
            Circle().fill(style.accent)
            if sending { ProgressView().tint(style.surface).controlSize(.small) }
            else { Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(style.surface) }
          }.frame(width: 40, height: 40)
        }.buttonStyle(PressStyle(scale: 0.94)).disabled(sending).accessibilityLabel("Send")
          .sensoryFeedback(.impact(weight: .light), trigger: sending) { _, now in now }
          .transition(.opacity.combined(with: .scale(scale: 0.8)))
      }
    }
  }
}

/// Quiet until listening; then a red stop square on a red tint, as in Familiar.
private struct MicButton: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let listening: Bool
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      ZStack {
        if listening {
          Circle().fill(style.danger.opacity(0.11))
          RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(style.danger).frame(width: 14, height: 14)
        } else {
          Image(systemName: "mic").font(.system(size: 18, weight: .regular)).foregroundStyle(style.ink)
        }
      }.frame(width: 40, height: 40).contentShape(Circle())
    }.buttonStyle(PressStyle(scale: 0.94)).accessibilityLabel(listening ? "Stop listening" : "Talk")
      .sensoryFeedback(.impact(weight: .light), trigger: listening)
  }
}

/// Loudness scrolling in from the right: quiet moments as faint dots, speech as red bars.
private struct Waveform: View {
  let levels: [Double]
  let color: Color
  var body: some View {
    Canvas { context, size in
      let (width, gap, low, high): (CGFloat, CGFloat, CGFloat, CGFloat) = (2.5, 3, 4, 28)
      let count = min(levels.count, Int((size.width + gap) / (width + gap)))
      for (i, level) in levels.suffix(count).enumerated() {
        let loud = level > 0.08
        let height = loud ? (low + level * (high - low)).rounded() : low
        let x = size.width - CGFloat(count - i) * (width + gap) + gap
        let bar = CGRect(x: x, y: (size.height - height) / 2, width: width, height: height)
        context.fill(Capsule().path(in: bar), with: .color(color.opacity(loud ? 1 : 0.35)))
      }
    }.accessibilityHidden(true)
  }
}

/// A glyph on a 40pt circle that shades as it's pressed, like Familiar's quiet buttons.
private struct IconButton: View {
  private var style: FeedbackStyle { ChangeRequests.shared.style }
  let symbol: String
  let label: String
  let action: () -> Void
  init(symbol: String, label: String, action: @escaping () -> Void) {
    (self.symbol, self.label, self.action) = (symbol, label, action)
  }
  var body: some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 17, weight: .regular)).foregroundStyle(style.ink)
        .frame(width: 40, height: 40).contentShape(Circle())
    }.buttonStyle(Shade()).accessibilityLabel(label)
  }
  private struct Shade: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
      configuration.label
        .background(FeedbackStyle.Agua.hover.opacity(configuration.isPressed ? 1 : 0), in: Circle())
        .scaleEffect(configuration.isPressed ? 0.94 : 1)
        .animation(FeedbackStyle.motion(FeedbackStyle.press), value: configuration.isPressed)
    }
  }
}
#endif

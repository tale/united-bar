import AppKit
import Network
import OSLog
import Observation

@MainActor
@Observable
final class FlightStore {
  private(set) var flight: Flight?
  private(set) var failure: Failure?
  private(set) var isLoading = false
  private(set) var fetchedDatetime: Date?
  private(set) var now = Date()
  private var pollTask: Task<Void, Never>?
  private var tickTask: Task<Void, Never>?
  private var wakeObserver: (any NSObjectProtocol)?
  private var pathMonitor: NWPathMonitor?
  private var interfaceNames: [String]?

  private var failureCount = 0

  // Sticky so one slow router probe can't fall back to the legacy portal
  private var isStarlink = false

  private static let endpoint = URL(
    string: "https://www.unitedwifi.com/portal/r/getAllSessionData")!
  private static let cruiseInterval = Duration.seconds(60)
  private static let landingInterval = Duration.seconds(15)
  private static let retryInterval = Duration.seconds(2)
  private static let maxFailureCount = 6

  private static let starlinkInterval = Duration.seconds(30)
  private static let readingPeriod: TimeInterval = 30
  private static let readingLag: TimeInterval = 12
  private static let minimumWait: TimeInterval = 5
  private static let staleAfter: TimeInterval = 10

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.waitsForConnectivity = true
    config.timeoutIntervalForResource = 30
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
  }()

  private let starlink = StarlinkPortal(session: session)

  func startPolling() {
    guard pollTask == nil else { return }

    restartPolling(isForced: false)
    startTicking()
    watchSystem()
  }

  func refreshNow() {
    restartPolling(isForced: true)
  }

  func refreshIfStale() {
    if let fetchedDatetime,
      Date().timeIntervalSince(fetchedDatetime) < Self.staleAfter
    {
      return
    }

    restartPolling(isForced: false)
  }

  // A fetch already in flight is about to deliver fresh data
  private func restartPolling(isForced: Bool) {
    guard !isLoading else { return }

    pollTask?.cancel()
    pollTask = Task { [weak self] in
      var isForced = isForced

      while !Task.isCancelled {
        let started = ContinuousClock.now
        await self?.refresh(isForced: isForced)
        isForced = false

        guard let deadline = self?.nextPoll(after: started) else { return }

        try? await Task.sleep(until: deadline)
      }
    }
  }

  private func nextPoll(after started: ContinuousClock.Instant)
    -> ContinuousClock.Instant
  {
    guard failureCount == 0 else {
      return started
        + min(
          Self.cruiseInterval, Self.retryInterval * (1 << (failureCount - 1)))
    }

    switch flight {
    case .starlink(let starlink):
      guard let telemetry = starlink.telemetry,
        !telemetry.isStale(at: Date())
      else { return started + Self.starlinkInterval }

      return .now + untilNextReading(after: telemetry.observedDatetime)
    case .legacy(let session) where session.flight.isLanding:
      return started + Self.landingInterval
    default:
      return started + Self.cruiseInterval
    }
  }

  // The datahub posts a reading every 30s, about 10s after the plane takes it
  private func untilNextReading(after observed: Date) -> Duration {
    let sinceDue = Date().timeIntervalSince(observed) - Self.readingLag
    let wait =
      Self.readingPeriod
      - sinceDue.truncatingRemainder(dividingBy: Self.readingPeriod)

    return .seconds(max(wait, Self.minimumWait))
  }

  private func startTicking() {
    tickTask?.cancel()
    tickTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let delay = self?.untilCountdownChanges() else { return }

        try? await Task.sleep(for: delay)
        self?.now = Date()
      }
    }
  }

  // The countdown rounds to the nearest minute, so it changes on the half minute
  private func untilCountdownChanges() -> Duration {
    guard let remaining = flight?.timeRemaining(at: Date()) else {
      return .seconds(60)
    }

    let seconds = Double(remaining.components.seconds)
    let past = (seconds - 30).truncatingRemainder(dividingBy: 60)
    return .seconds((past > 0 ? past : past + 60) + 0.5)
  }

  private func watchSystem() {
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshNow() }
    }

    let monitor = NWPathMonitor()
    // VPN and relay tunnels come and go without the network changing
    monitor.pathUpdateHandler = { [weak self] path in
      let names =
        path.status == .satisfied
        ? path.availableInterfaces
          .filter { $0.type == .wifi || $0.type == .wiredEthernet }
          .map(\.name)
        : []
      Task { @MainActor in self?.networkChanged(to: names) }
    }
    monitor.start(queue: .main)
    pathMonitor = monitor
  }

  // The first update only reports the network we started on
  private func networkChanged(to names: [String]) {
    defer { interfaceNames = names }
    guard let interfaceNames, names != interfaceNames, !names.isEmpty else {
      return
    }

    refreshNow()
  }

  // Overlapping fetches could land out of order
  private func refresh(isForced: Bool) async {
    guard !isLoading else { return }

    isLoading = true
    defer { isLoading = false }

    do {
      let fetched = try await fetchFlight(isForced: isForced)
      flight = fetched
      fetchedDatetime = Date()
      now = Date()
      failure = nil
      failureCount = 0
      startTicking()

      log(fetched)
    } catch {
      failureCount = min(failureCount + 1, Self.maxFailureCount)
      failure = Failure(error)

      if failureCount == Self.maxFailureCount {
        isStarlink = false
      }

      Logger.flight.error(
        "refresh failed: \(String(describing: error), privacy: .public)")
    }
  }

  private func log(_ fetched: Flight) {
    let schedule = fetched.schedule
    let source: String
    switch fetched {
    case .legacy: source = "legacy"
    case .starlink(let flight):
      source = flight.telemetry == nil ? "starlink, no telemetry" : "starlink"
    }

    let remaining =
      fetched.timeRemaining(at: Date())?.formatted(
        .units(allowed: [.hours, .minutes], width: .narrow)) ?? "unknown"

    Logger.flight.info(
      """
      \(schedule.callSign, privacy: .public) \
      \(schedule.origin.airportCode, privacy: .public)→\
      \(schedule.destination.airportCode, privacy: .public) \
      \(remaining, privacy: .public) remaining (\(source, privacy: .public))
      """)
  }

  private func fetchFlight(isForced: Bool) async throws -> Flight {
    if let router = await starlink.router() {
      isStarlink = true
      return .starlink(
        try await starlink.fetch(router: router, isForced: isForced))
    }

    guard !isStarlink else { throw FetchError.routerUnreachable }

    return .legacy(try await fetchLegacySession())
  }

  private func fetchLegacySession() async throws -> SessionData {
    var request = URLRequest(url: Self.endpoint)
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let (data, response) = try await Self.session.data(for: request)

    // On the ground the endpoint redirects to United's in-flight marketing page
    // which returns a 200 but with HTML
    guard let http = response as? HTTPURLResponse,
      http.statusCode == 200,
      let contentType = http.value(forHTTPHeaderField: "Content-Type"),
      !contentType.localizedCaseInsensitiveContains("html")
    else {
      throw FetchError.unavailable
    }

    let decoded = try JSONDecoder().decode(SessionData.self, from: data)
    if decoded.flight.flightNumber.isEmpty {
      throw FetchError.illegalData
    }

    return decoded
  }

  enum Failure {
    case notConnected
    case noFlight
    case unreadable
    case portal(status: Int)
    case offline(String)

    init(_ error: Error) {
      if let fetch = error as? FetchError {
        switch fetch {
        case .unavailable, .routerUnreachable: self = .notConnected
        case .illegalData: self = .noFlight
        }

        return
      }

      if let portal = error as? StarlinkPortal.PortalError {
        switch portal {
        case .rejected(let status): self = .portal(status: status)
        case .unexpectedContent: self = .unreadable
        case .noFlight: self = .noFlight
        }

        return
      }

      if error is DecodingError {
        self = .unreadable
        return
      }

      self = .offline(error.localizedDescription)
    }
  }

  enum FetchError: LocalizedError {
    case unavailable
    case routerUnreachable
    case illegalData

    var errorDescription: String? {
      switch self {
      case .unavailable: "the portal redirected us off the aircraft network"
      case .routerUnreachable: "the Starlink router stopped answering"
      case .illegalData: "the portal published no flight"
      }
    }
  }
}

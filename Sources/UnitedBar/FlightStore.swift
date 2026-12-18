import Foundation
import OSLog
import Observation

@MainActor
@Observable
final class FlightStore {
  private(set) var flight: Flight?
  private(set) var aircraftImageData: Data?
  private(set) var failure: Failure?
  private(set) var isLoading = false
  private(set) var fetchedDatetime: Date?
  private var pollTask: Task<Void, Never>?
  private var imageTask: Task<Void, Never>?

  private var imageKey: String?
  private var failureCount = 0

  // Sticky so one slow router probe can't fall back to the legacy portal
  private var isStarlink = false

  private static let endpoint = URL(
    string: "https://www.unitedwifi.com/portal/r/getAllSessionData")!
  private static let cruiseInterval = Duration.seconds(60)
  private static let landingInterval = Duration.seconds(5)
  private static let retryInterval = Duration.seconds(2)
  private static let maxFailureCount = 6

  private static let starlinkInterval = Duration.seconds(30)

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.waitsForConnectivity = true
    config.timeoutIntervalForResource = 30
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
  }()

  private let starlink = StarlinkPortal(session: session)
  private let jets = JetModel(session: session)

  func startPolling() {
    guard pollTask == nil else { return }

    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        await self?.refresh()

        guard let interval = self?.pollInterval else { return }

        try? await Task.sleep(for: interval)
      }
    }
  }

  private var pollInterval: Duration {
    guard failureCount == 0 else {
      return min(
        Self.cruiseInterval, Self.retryInterval * (1 << (failureCount - 1)))
    }

    switch flight {
    case .starlink: return Self.starlinkInterval
    case .legacy(let session) where session.flight.isLanding:
      return Self.landingInterval
    default: return Self.cruiseInterval
    }
  }

  // Overlapping fetches could land out of order
  func refresh() async {
    guard !isLoading else { return }

    isLoading = true
    defer { isLoading = false }

    do {
      let fetched = try await fetchFlight()
      flight = fetched
      fetchedDatetime = Date()
      failure = nil
      failureCount = 0

      log(fetched)

      updateImage(for: fetched)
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

  // A first jet download can take a minute on cabin Wi-Fi
  private func updateImage(for flight: Flight) {
    let key: String? =
      switch flight {
      case .legacy(let session):
        session.flight.equipmentCode.nonEmpty.map { "legacy \($0)" }
      case .starlink(let flight):
        flight.tailNumber.nonEmpty.map { "starlink \($0)" }
      }
    guard key != imageKey else { return }

    imageTask?.cancel()
    imageKey = key
    aircraftImageData = nil
    guard let key else { return }

    imageTask = Task { [weak self] in
      let data = await self?.loadImage(for: flight)
      guard let self, !Task.isCancelled, imageKey == key else { return }

      // Clearing the key retries on the next poll
      if let data {
        aircraftImageData = data
      } else {
        imageKey = nil
      }
    }
  }

  private func loadImage(for flight: Flight) async -> Data? {
    switch flight {
    case .legacy(let session): return await legacyImage(for: session.flight)
    case .starlink(let flight): return await jetImage(for: flight.tailNumber)
    }
  }

  private func legacyImage(for info: FlightInfo) async -> Data? {
    let candidates = await AircraftManifest.shared.urls(
      equipmentCode: info.equipmentCode)

    guard !candidates.isEmpty else {
      Logger.flight.error(
        "no render for equipment \(info.equipmentCode, privacy: .public)")
      return nil
    }

    for url in candidates {
      do {
        let data = try await Self.render(from: url)
        Logger.flight.info(
          """
          render \(url.lastPathComponent, privacy: .public) \
          \(data.count, privacy: .public) bytes
          """)

        return data
      } catch {
        Logger.flight.error(
          """
          render \(url.lastPathComponent, privacy: .public) failed: \
          \(error.localizedDescription, privacy: .public)
          """)
      }
    }

    return nil
  }

  private func jetImage(for tailNumber: String) async -> Data? {
    do {
      return try await jets.image(tailNumber: tailNumber)
    } catch {
      Logger.flight.error(
        """
        jet for \(tailNumber, privacy: .public) failed: \
        \(String(describing: error), privacy: .public)
        """)
      return nil
    }
  }

  private static func render(from url: URL) async throws -> Data {
    let (data, response) = try await session.data(from: url)
    guard let http = response as? HTTPURLResponse,
      http.statusCode == 200,
      let contentType = http.value(forHTTPHeaderField: "Content-Type"),
      contentType.localizedCaseInsensitiveContains("image")
    else {
      throw FetchError.notAnImage
    }

    return data
  }

  private func fetchFlight() async throws -> Flight {
    if let router = await starlink.router() {
      isStarlink = true
      return .starlink(try await starlink.fetch(router: router))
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
        case .notAnImage: self = .unreadable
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
    case notAnImage

    var errorDescription: String? {
      switch self {
      case .unavailable: "the portal redirected us off the aircraft network"
      case .routerUnreachable: "the Starlink router stopped answering"
      case .illegalData: "the portal published no flight"
      case .notAnImage: "the portal served something that isn't an image"
      }
    }
  }
}

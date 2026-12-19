import CoreLocation
import Foundation
import OSLog

actor StarlinkPortal {
  private static let routerEndpoint = URL(
    string: "https://www.unitedwifi.com/starlinkrouter/sandbox-client")!
  private static let tokenEndpoint = URL(
    string: "https://onboard.united.com/api/auth/token")!
  private static let statusEndpoint = URL(
    string: "https://onboard.united.com/api/flight/status")!
  private static let weatherEndpoint = URL(
    string: "https://onboard.united.com/api/flight/weather")!
  private static let positionBase = URL(
    string: "https://datahub.flightpath3d.com/flightapi/flights")!
  private static let airportEndpoint = URL(
    string:
      "https://flightpath3d.united.com/fp3d_fcgi-php/portal/public/index.php")!

  private static let tokenMargin: TimeInterval = 5 * 60
  private static let fallbackTokenLifetime: TimeInterval = 30 * 60
  private static let weatherLifetime: TimeInterval = 15 * 60
  private static let cruiseStatusLifetime: TimeInterval = 2 * 60
  fileprivate static let arrivalWindow: TimeInterval = 20 * 60

  private let session: URLSession
  private var token: Token?
  private var status: CachedStatus?
  private var forecast: (value: Forecast, fetchedDatetime: Date)?
  private var lastTelemetry: (flightNumber: String, reading: Telemetry)?
  private var airports: [String: Airport] = [:]

  init(session: URLSession) {
    self.session = session
  }

  struct Router: Decodable {
    let routerId: String
    let sandboxId: Int
    let clientId: String
    let sandboxed: Bool
  }

  enum PortalError: LocalizedError {
    case rejected(status: Int)
    case unexpectedContent
    case noFlight

    var errorDescription: String? {
      switch self {
      case .rejected(let status): "the onboard portal answered HTTP \(status)"
      case .unexpectedContent:
        "the onboard portal answered with something other than JSON"
      case .noFlight: "the onboard portal published no flight"
      }
    }
  }

  private struct Token {
    let hash: String
    let clientId: String
    let expiresDatetime: Date
  }

  private struct CachedStatus {
    let value: FlightStatus
    let fetchedDatetime: Date
    var lifetime: TimeInterval = 0
  }

  func router() async -> Router? {
    var request = URLRequest(url: Self.routerEndpoint, timeoutInterval: 5)
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    guard let (data, response) = try? await session.data(for: request),
      let http = response as? HTTPURLResponse, http.statusCode == 200
    else { return nil }

    return try? JSONDecoder().decode(Router.self, from: data)
  }

  func fetch(router: Router, isForced: Bool) async throws -> StarlinkFlight {
    let status = try await currentStatus(router: router, isForced: isForced)
    guard let flightNumber = status.flightNumber?.nonEmpty else {
      throw PortalError.noFlight
    }

    async let origin = airport(iata: status.origin)
    async let destination = airport(iata: status.destination)
    async let reading = telemetry(
      tailNumber: status.tailNumber, flightNumber: flightNumber)
    async let weather = destinationWeather(
      router: router, airportCode: status.destination)

    let schedule = Schedule(
      status, flightNumber: flightNumber, origin: await origin,
      destination: await destination)

    let flight = StarlinkFlight(
      schedule: schedule,
      tailNumber: status.tailNumber ?? "",
      aircraftType: await reading.aircraftType,
      departureStatus: Punctuality(
        status.departureStatus,
        delay: delay(
          actual: status.departureDelayMinutes,
          estimated: status.estimatedDepartureDelayMinutes,
          hasHappened: schedule.isDeparted)),
      arrivalStatus: Punctuality(
        status.arrivalStatus,
        delay: delay(
          actual: status.arrivalDelayMinutes,
          estimated: status.estimatedArrivalDelayMinutes,
          hasHappened: schedule.isArrived)),
      isSandboxed: router.sandboxed,
      telemetry: await reading.telemetry,
      forecast: await weather)

    self.status?.lifetime = flight.isCruising ? Self.cruiseStatusLifetime : 0
    return flight
  }

  // Gates and times only move on the ground or close to landing
  private func currentStatus(router: Router, isForced: Bool) async throws
    -> FlightStatus
  {
    if !isForced, let status,
      Date().timeIntervalSince(status.fetchedDatetime) < status.lifetime
    {
      return status.value
    }

    let fresh = try await flightStatus(router: router).flightInformation
    status = CachedStatus(value: fresh, fetchedDatetime: Date())
    return fresh
  }

  // Tokens can be revoked before they expire
  private func flightStatus(router: Router) async throws -> Status {
    let hash = try await sessionToken(router: router)

    do {
      return try await load(Self.statusEndpoint, sessionToken: hash)
    } catch PortalError.rejected {
      if token?.hash == hash { token = nil }
      let fresh = try await sessionToken(router: router)
      return try await load(Self.statusEndpoint, sessionToken: fresh)
    }
  }

  private func sessionToken(router: Router) async throws -> String {
    if let token, token.clientId == router.clientId,
      token.expiresDatetime.timeIntervalSinceNow > Self.tokenMargin
    {
      return token.hash
    }

    var request = URLRequest(url: Self.tokenEndpoint)
    request.setValue(router.clientId, forHTTPHeaderField: "x-obp-client-id")
    request.setValue(router.routerId, forHTTPHeaderField: "x-obp-router-id")
    request.setValue(
      String(router.sandboxId), forHTTPHeaderField: "x-obp-sandbox-id")

    let auth: Auth = try await load(request)
    let expires =
      auth.token.expiresAt.flatMap { try? Date($0, strategy: .iso8601) }
      ?? Date().addingTimeInterval(Self.fallbackTokenLifetime)

    token = Token(
      hash: auth.token.hash, clientId: router.clientId, expiresDatetime: expires
    )
    return auth.token.hash
  }

  private func destinationWeather(router: Router, airportCode: String?) async
    -> Forecast?
  {
    guard let airportCode else { return nil }

    let cached = forecast?.value.airportCode == airportCode ? forecast : nil
    if let cached,
      Date().timeIntervalSince(cached.fetchedDatetime) < Self.weatherLifetime
    {
      return cached.value
    }

    do {
      let hash = try await sessionToken(router: router)
      let report: Weather = try await load(
        Self.weatherEndpoint, sessionToken: hash)
      let fresh = Forecast(report, airportCode: airportCode)
      forecast = (fresh, Date())
      return fresh
    } catch {
      Logger.flight.error(
        "weather failed: \(error.localizedDescription, privacy: .public)")
      return cached?.value
    }
  }

  // Keyed by tail, so the datahub can still be serving the previous leg
  private func telemetry(tailNumber: String?, flightNumber: String) async
    -> (telemetry: Telemetry?, aircraftType: String?)
  {
    let kept =
      lastTelemetry?.flightNumber == flightNumber ? lastTelemetry?.reading : nil
    guard let tailNumber = tailNumber?.nonEmpty else { return (kept, nil) }

    let url = Self.positionBase.appending(path: tailNumber)
      .appending(path: "last")

    do {
      let position: Position = try await load(URLRequest(url: url))
      guard isSameFlight(position.flightNumber, flightNumber),
        let reading = Telemetry(position)
      else { return (kept, position.aircraftType) }

      lastTelemetry = (flightNumber, reading)
      return (reading, position.aircraftType)
    } catch {
      Logger.flight.error(
        "position failed: \(error.localizedDescription, privacy: .public)")
      return (kept, nil)
    }
  }

  private func airport(iata: String?) async -> Airport? {
    guard let iata = iata?.nonEmpty else { return nil }
    if let cached = airports[iata] { return cached }

    var components = URLComponents(
      url: Self.airportEndpoint, resolvingAgainstBaseURL: false)!
    components.queryItems = [
      URLQueryItem(name: "_url", value: "/flightinfo/getAirportInfo"),
      URLQueryItem(name: "IATA", value: iata),
    ]

    guard
      let airport: Airport = try? await load(URLRequest(url: components.url!))
    else { return nil }

    airports[iata] = airport
    return airport
  }

  private func load<Body: Decodable>(_ url: URL, sessionToken: String)
    async throws -> Body
  {
    var request = URLRequest(url: url)
    request.setValue(sessionToken, forHTTPHeaderField: "x-session-id")
    return try await load(request)
  }

  private func load<Body: Decodable>(_ request: URLRequest) async throws -> Body
  {
    var request = request
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw PortalError.unexpectedContent
    }

    guard http.statusCode == 200 else {
      throw PortalError.rejected(status: http.statusCode)
    }

    guard let contentType = http.value(forHTTPHeaderField: "Content-Type"),
      contentType.localizedCaseInsensitiveContains("json")
    else { throw PortalError.unexpectedContent }

    return try JSONDecoder().decode(Body.self, from: data)
  }

  private struct Auth: Decodable {
    let token: Hash

    struct Hash: Decodable {
      let hash: String
      let expiresAt: String?
    }
  }

  private struct Status: Decodable {
    let flightInformation: FlightStatus
  }

  fileprivate struct Airport: Decodable {
    let airport: String?
    let city: String?
    let latitude: String?
    let longitude: String?
    let hoursOffset: String?

    private enum CodingKeys: String, CodingKey {
      case airport, city, latitude, longitude
      case hoursOffset = "hours_offset"
    }
  }

  fileprivate struct Position: Decodable {
    let uid: String?
    let flightNumber: String?
    let aircraftType: String?
    let time: Double?
    let altitudeFeet: Double?
    let groundSpeedKnots: Double?
    let trueHeading: Double?
    let presentLat: Double?
    let presentLon: Double?
    let presentPhase: String?
    let weightOnWheels: Int?
    let positionValid: Bool?
  }

  fileprivate struct Weather: Decodable {
    let currentWeather: Current?
    let weatherForecast: [Day]?

    struct Current: Decodable {
      let airportCode: String?
      let sky: Int?
      let skyDesc: String?
      let temperature: Temperature?
    }

    struct Day: Decodable {
      let dayOfWeek: String?
      let sky: Int?
      let highTemperature: Temperature?
      let lowTemperature: Temperature?
    }

    struct Temperature: Decodable {
      let celsius: Double?

      var measurement: Measurement<UnitTemperature>? {
        celsius.map { Measurement(value: $0, unit: .celsius) }
      }
    }
  }

  fileprivate struct FlightStatus: Decodable {
    let operatingAirlineCode: String?
    let flightNumber: String?
    let tailNumber: String?

    let origin: String?
    let originCity: String?
    let departureAirport: String?
    let departureTerminal: String?
    let departureGate: String?
    let departureStatus: Status?
    let departureDelayMinutes: String?
    let estimatedDepartureDelayMinutes: String?
    let departureDateTime: String?
    let departureUTCDateTime: String?
    let estimatedDepartureTime: String?
    let estimatedDepartureUTCTime: String?
    let actualDepartureTime: String?
    let actualDepartureUTCTime: String?

    let destination: String?
    let destinationCity: String?
    let arrivalAirport: String?
    let arrivalTerminal: String?
    let arrivalGate: String?
    let arrivalBagClaimUnit: String?
    let arrivalStatus: Status?
    let arrivalDelayMinutes: String?
    let estimatedArrivalDelayMinutes: String?
    let arrivalDateTime: String?
    let arrivalUTCDateTime: String?
    let estimatedArrivalTime: String?
    let estimatedArrivalUTCTime: String?
    let actualArrivalTime: String?
    let actualArrivalUTCTime: String?

    struct Status: Decodable {
      let code: String?
      let description: String?
    }
  }
}

extension Schedule {
  fileprivate init(
    _ status: StarlinkPortal.FlightStatus, flightNumber: String,
    origin: StarlinkPortal.Airport?, destination: StarlinkPortal.Airport?
  ) {
    self.init(
      airlineCode: status.operatingAirlineCode?.nonEmpty ?? "UA",
      flightNumber: flightNumber,
      origin: Endpoint(
        airportCode: status.origin ?? "",
        airport: origin,
        city: status.originCity,
        terminal: status.departureTerminal,
        gate: status.departureGate,
        baggageClaim: nil,
        times: [
          (status.departureDateTime, status.departureUTCDateTime),
          (status.estimatedDepartureTime, status.estimatedDepartureUTCTime),
          (status.actualDepartureTime, status.actualDepartureUTCTime),
        ]),
      destination: Endpoint(
        airportCode: status.destination ?? "",
        airport: destination,
        city: status.destinationCity,
        terminal: status.arrivalTerminal,
        gate: status.arrivalGate,
        baggageClaim: status.arrivalBagClaimUnit,
        times: [
          (status.arrivalDateTime, status.arrivalUTCDateTime),
          (status.estimatedArrivalTime, status.estimatedArrivalUTCTime),
          (status.actualArrivalTime, status.actualArrivalUTCTime),
        ]))
  }
}

extension Schedule.Endpoint {
  // Some UTC times are null, so the airport's offset is the fallback
  fileprivate init(
    airportCode: String, airport: StarlinkPortal.Airport?, city: String?,
    terminal: String?, gate: String?, baggageClaim: String?,
    times: [(String?, String?)]
  ) {
    let parsed = times.map { (wallClock($0.0), wallClock($0.1)) }
    let pairedOffset = parsed.lazy.compactMap { local, utc -> Int? in
      guard let local, let utc else { return nil }
      return Int(local.timeIntervalSince(utc))
    }.first
    let airportOffset = airport?.hoursOffset.flatMap(Double.init)
      .map { Int($0 * 3600) }
    let offset = pairedOffset ?? airportOffset

    let resolved = parsed.map { local, utc -> Date? in
      if let utc { return utc }
      guard let local, let offset else { return nil }
      return local.addingTimeInterval(-Double(offset))
    }

    var coordinate: CLLocationCoordinate2D?
    if let latitude = airport?.latitude.flatMap(Double.init),
      let longitude = airport?.longitude.flatMap(Double.init)
    {
      coordinate = CLLocationCoordinate2D(
        latitude: latitude, longitude: longitude)
    }

    self.init(
      airportCode: airportCode,
      name: airport?.airport?.nonEmpty,
      city: airport?.city?.nonEmpty ?? city?.nonEmpty?.capitalized,
      timeZone: offset.flatMap(TimeZone.init(secondsFromGMT:)),
      coordinate: coordinate,
      terminal: terminal?.nonEmpty,
      concourse: nil,
      gate: gate?.nonEmpty,
      baggageClaim: baggageClaim?.nonEmpty,
      scheduled: resolved[0],
      estimated: resolved[1],
      actual: resolved[2])
  }
}

extension StarlinkFlight {
  fileprivate var isCruising: Bool {
    guard isDeparted, !schedule.isArrived,
      let arrival = schedule.destination.current
    else { return false }

    return arrival.timeIntervalSinceNow > StarlinkPortal.arrivalWindow
  }
}

private func isSameFlight(_ callSign: String?, _ flightNumber: String) -> Bool {
  guard let callSign else { return false }

  let digits = callSign.drop { $0.isLetter }
  guard let tracked = Int(digits), let expected = Int(flightNumber) else {
    return false
  }

  return tracked == expected
}

private func delay(actual: String?, estimated: String?, hasHappened: Bool)
  -> Int?
{
  let actual = actual?.nonEmpty.flatMap { Int($0) }
  let estimated = estimated?.nonEmpty.flatMap { Int($0) }

  return hasHappened ? actual ?? estimated : estimated ?? actual
}

extension Punctuality {
  fileprivate init?(
    _ status: StarlinkPortal.FlightStatus.Status?, delay: Int?
  ) {
    guard let status, let description = status.description?.nonEmpty else {
      return nil
    }

    self.init(
      code: status.code?.nonEmpty, description: description,
      delayMinutes: delay)
  }
}

extension Telemetry {
  fileprivate init?(_ position: StarlinkPortal.Position) {
    guard position.positionValid == true, let uid = position.uid,
      let time = position.time, let latitude = position.presentLat,
      let longitude = position.presentLon, let altitude = position.altitudeFeet,
      let groundSpeed = position.groundSpeedKnots,
      let heading = position.trueHeading
    else { return nil }

    self.init(
      flightId: uid,
      observedDatetime: Date(timeIntervalSince1970: time),
      coordinate: CLLocationCoordinate2D(
        latitude: latitude, longitude: longitude),
      altitude: Measurement(value: altitude, unit: .feet),
      groundSpeed: Measurement(value: groundSpeed, unit: .knots),
      heading: Measurement(value: heading, unit: .degrees),
      phase: Phase(position.presentPhase ?? ""),
      isOnGround: position.weightOnWheels == 1)
  }
}

extension Forecast {
  fileprivate init(_ report: StarlinkPortal.Weather, airportCode: String) {
    let current = report.currentWeather.map {
      Day(
        weekday: nil, skyCode: $0.sky, summary: $0.skyDesc?.nonEmpty,
        temperature: $0.temperature?.measurement, high: nil, low: nil)
    }

    self.init(
      airportCode: airportCode,
      current: current,
      days: (report.weatherForecast ?? []).map {
        Day(
          weekday: $0.dayOfWeek, skyCode: $0.sky, summary: nil,
          temperature: nil, high: $0.highTemperature?.measurement,
          low: $0.lowTemperature?.measurement)
      })
  }
}

// Read as GMT so subtracting UTC from local recovers the airport's offset
private let wallClockFormat = Date.ParseStrategy(
  format: """
    \(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)T\
    \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\
    \(minute: .twoDigits):\(second: .twoDigits)
    """,
  locale: Locale(identifier: "en_US_POSIX"),
  timeZone: .gmt)

private func wallClock(_ text: String?) -> Date? {
  guard let text, !text.isEmpty else { return nil }
  return try? wallClockFormat.parse(String(text.prefix(19)))
}

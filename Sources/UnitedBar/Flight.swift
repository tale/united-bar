import CoreLocation
import Foundation

enum Flight {
  case legacy(SessionData)
  case starlink(StarlinkFlight)
}

struct Schedule {
  let airlineCode: String
  let flightNumber: String
  let origin: Endpoint
  let destination: Endpoint

  struct Endpoint {
    let airportCode: String
    let name: String?
    let city: String?
    let timeZone: TimeZone?
    let coordinate: CLLocationCoordinate2D?
    let terminal: String?
    let concourse: String?
    let gate: String?
    let baggageClaim: String?
    let scheduled: Date?
    let estimated: Date?
    let actual: Date?

    var current: Date? { actual ?? estimated ?? scheduled }
  }
}

struct StarlinkFlight {
  let schedule: Schedule
  let tailNumber: String
  let aircraftType: String?
  let departureStatus: Punctuality?
  let arrivalStatus: Punctuality?
  let isSandboxed: Bool
  let telemetry: Telemetry?
  let forecast: Forecast?
}

struct Punctuality {
  let code: String?
  let description: String
  let delayMinutes: Int?
}

struct Telemetry {
  let flightId: String
  let observedDatetime: Date
  let coordinate: CLLocationCoordinate2D
  let altitude: Measurement<UnitLength>
  let groundSpeed: Measurement<UnitSpeed>
  let heading: Measurement<UnitAngle>
  let phase: Phase
  let isOnGround: Bool

  enum Phase: Equatable {
    case taxiOut, takeoff, climb, cruise, descent, approach, landing, taxiIn
    case other(String)

    init(_ raw: String) {
      switch raw {
      case "Taxi-Origin": self = .taxiOut
      case "Takeoff": self = .takeoff
      case "Climb": self = .climb
      case "Cruise": self = .cruise
      case "Descent": self = .descent
      case "Approach": self = .approach
      case "Landing": self = .landing
      case "Taxi-Destination": self = .taxiIn
      default: self = .other(raw)
      }
    }
  }
}

struct Forecast {
  let airportCode: String
  let current: Day?
  let days: [Day]

  struct Day {
    let weekday: String?
    let skyCode: Int?
    let summary: String?
    let temperature: Measurement<UnitTemperature>?
    let high: Measurement<UnitTemperature>?
    let low: Measurement<UnitTemperature>?
  }
}

let compassPoints = [
  "N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
  "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW",
]

extension Flight {
  var schedule: Schedule {
    switch self {
    case .legacy(let session): session.schedule
    case .starlink(let flight): flight.schedule
    }
  }

  var isDeparted: Bool {
    switch self {
    case .legacy(let session): session.schedule.isDeparted
    case .starlink(let flight): flight.isDeparted
    }
  }

  // Portal times carry no zone, so count down from its minutes remaining
  func timeRemaining(at now: Date) -> Duration? {
    switch self {
    case .legacy(let session):
      session.flight.timeRemaining.map { reported in
        let elapsed = now.timeIntervalSince(session.receivedDatetime)
        return reported > .zero
          ? max(reported - .seconds(elapsed), .zero) : reported
      }
    case .starlink(let flight): flight.timeRemaining(at: now)
    }
  }

  func progress(at now: Date) -> Double {
    switch self {
    case .legacy(let session): session.flight.progress
    case .starlink(let flight): flight.progress(at: now)
    }
  }
}

extension Schedule {
  var callSign: String {
    [airlineCode, flightNumber].filter { !$0.isEmpty }.joined(separator: " ")
  }

  var isDeparted: Bool { origin.actual != nil }
  var isArrived: Bool { destination.actual != nil }

  func timeRemaining(at now: Date, isDeparted: Bool) -> Duration? {
    guard !isArrived, isDeparted, let arrival = destination.current else {
      return nil
    }

    return .seconds(arrival.timeIntervalSince(now).rounded())
  }

  func progress(at now: Date, isDeparted: Bool) -> Double {
    guard !isArrived else { return 1 }
    guard isDeparted, let departure = origin.current,
      let arrival = destination.current
    else { return 0 }

    let total = arrival.timeIntervalSince(departure)
    guard total > 0 else { return 0 }

    return min(max(now.timeIntervalSince(departure) / total, 0), 1)
  }
}

extension StarlinkFlight {
  var isDeparted: Bool {
    schedule.isDeparted || telemetry?.hasDeparted == true
  }

  func timeRemaining(at now: Date) -> Duration? {
    schedule.timeRemaining(at: now, isDeparted: isDeparted)
  }

  func progress(at now: Date) -> Double {
    schedule.progress(at: now, isDeparted: isDeparted)
  }
}

extension Telemetry {
  // An unknown phase could still be at the gate
  var hasDeparted: Bool {
    switch phase {
    case .taxiOut, .other: false
    case .takeoff, .climb, .cruise, .descent, .approach, .landing, .taxiIn:
      true
    }
  }

  private static let staleAfter: TimeInterval = 2 * 60

  func isStale(at now: Date) -> Bool {
    now.timeIntervalSince(observedDatetime) > Self.staleAfter
  }

  var headingPoint: String {
    let degrees = heading.converted(to: .degrees).value
    let normalized = (degrees.truncatingRemainder(dividingBy: 360) + 360)
      .truncatingRemainder(dividingBy: 360)
    let index = Int((normalized / 22.5).rounded()) % compassPoints.count
    return compassPoints[index]
  }

  func distance(to endpoint: Schedule.Endpoint) -> Measurement<UnitLength>? {
    guard let target = endpoint.coordinate else { return nil }

    let here = CLLocation(
      latitude: coordinate.latitude, longitude: coordinate.longitude)
    let there = CLLocation(
      latitude: target.latitude, longitude: target.longitude)
    return Measurement(value: here.distance(from: there), unit: .meters)
  }
}

extension SessionData {
  var schedule: Schedule {
    Schedule(
      airlineCode: flight.airlineCode, flightNumber: flight.flightNumber,
      origin: Schedule.Endpoint(flight.origin),
      destination: Schedule.Endpoint(flight.destination))
  }

  // The portal's weather is for the destination
  var forecast: Forecast? {
    guard let weather else { return nil }

    return Forecast(
      airportCode: flight.destination.airportCode,
      current: weather.current.map(Forecast.Day.init),
      days: weather.forecast.map(Forecast.Day.init))
  }
}

extension Forecast.Day {
  fileprivate init(_ conditions: SessionData.Conditions) {
    self.init(
      weekday: conditions.day.nonEmpty, skyCode: conditions.code,
      summary: conditions.summary.nonEmpty, temperature: conditions.temperature,
      high: conditions.high, low: conditions.low)
  }
}

extension Schedule.Endpoint {
  fileprivate init(_ endpoint: FlightInfo.Endpoint) {
    self.init(
      airportCode: endpoint.airportCode,
      name: endpoint.summary.replacing(/\s*\([A-Z]{3}\)$/, with: "").nonEmpty,
      city: endpoint.cityState.nonEmpty,
      timeZone: endpoint.current?.timeZone,
      coordinate: nil,
      terminal: endpoint.terminal.nonEmpty,
      concourse: endpoint.concourse.nonEmpty,
      gate: endpoint.gate.nonEmpty,
      baggageClaim: nil,
      scheduled: endpoint.scheduled?.date,
      estimated: endpoint.estimated?.date,
      actual: endpoint.actual?.date)
  }
}

extension String {
  var nonEmpty: String? {
    let trimmed = trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? nil : trimmed
  }
}

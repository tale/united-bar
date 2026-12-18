import AppKit
import SwiftUI

struct StarlinkView: View {
  let flight: StarlinkFlight
  let store: FlightStore

  private var schedule: Schedule { flight.schedule }

  var body: some View {
    let now = Date()

    VStack(alignment: .leading, spacing: 0) {
      banner(at: now)

      VStack(alignment: .leading, spacing: 16) {
        if let telemetry = flight.telemetry {
          readings(telemetry, at: now)
          Divider()
        }

        arrival
        Divider()
        footer(at: now)
      }
      .padding(18)
    }
    .frame(width: 400)
  }

  private func banner(at now: Date) -> some View {
    VStack(spacing: 14) {
      header
      jet
      hero(at: now)

      FlightPath(progress: flight.progress(at: now), tint: .white)
        .frame(height: 46)
        .padding(.horizontal, 4)

      HStack(alignment: .top) {
        endpoint(schedule.origin, alignment: .leading)
        Spacer(minLength: 16)
        endpoint(schedule.destination, alignment: .trailing)
      }
    }
    .padding(.horizontal, 18)
    .padding(.top, 16)
    .padding(.bottom, 20)
    .background(SkyGradient(daylight: daylight(at: now)))
    .environment(\.colorScheme, .dark)
  }

  private func daylight(at now: Date) -> SkyGradient.Daylight {
    let endpoint =
      flight.progress(at: now) < 0.5 ? schedule.origin : schedule.destination
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = endpoint.timeZone ?? .current

    switch calendar.component(.hour, from: now) {
    case 6..<8, 17..<20: return .twilight
    case 8..<17: return .day
    default: return .night
    }
  }

  private var header: some View {
    HStack(alignment: .center, spacing: 10) {
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: schedule.callSign)
          .font(.title3.weight(.bold))

        if !equipment.isEmpty {
          Text(verbatim: equipment)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      Spacer(minLength: 8)

      Text(verbatim: flight.stage)
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.white.opacity(0.18), in: .capsule)

      actions
    }
  }

  @ViewBuilder
  private var jet: some View {
    if let data = store.aircraftImageData, let image = NSImage(data: data) {
      Image(nsImage: image)
        .resizable()
        .scaledToFit()
        .frame(maxWidth: 300)
        .frame(height: 120)
        .rotationEffect(.degrees(pitch))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 10)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .accessibilityHidden(true)
    }
  }

  // Negative tilts the nose up
  private var pitch: Double {
    switch flight.telemetry?.phase {
    case .takeoff, .climb: -7
    case .descent, .approach: 5
    default: 0
    }
  }

  private var actions: some View {
    Menu {
      Button("Refresh", systemImage: "arrow.clockwise") {
        Task { await store.refresh() }
      }
      .keyboardShortcut("r")
      .disabled(store.isLoading)

      Divider()

      Button("Quit United Bar") { NSApp.terminate(nil) }
        .keyboardShortcut("q")
    } label: {
      Image(systemName: "ellipsis.circle")
        .font(.title3)
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
  }

  private var equipment: String {
    [flight.aircraftType.map(aircraftName), flight.tailNumber.nonEmpty]
      .compactMap { $0 }
      .joined(separator: " · ")
  }

  @ViewBuilder
  private func hero(at now: Date) -> some View {
    let destination = schedule.destination
    let origin = schedule.origin

    if schedule.isArrived, let arrived = destination.actual {
      headline(
        "Arrived", caption: "at \(time(arrived, at: destination))",
        punctuality: flight.arrivalStatus)
    } else if let remaining = flight.timeRemaining(at: now) {
      let isOverdue = remaining < .zero
      let magnitude = isOverdue ? .zero - remaining : remaining
      let arrival =
        destination.current.map { " · arrives \(time($0, at: destination))" }
        ?? ""

      headline(
        magnitude.formatted(hoursMinutes),
        caption: (isOverdue ? "overdue" : "remaining") + arrival,
        punctuality: flight.arrivalStatus)
    } else if let departure = origin.current {
      headline(
        time(departure, at: origin),
        caption: origin.estimated == nil
          ? "scheduled departure" : "estimated departure",
        punctuality: flight.departureStatus)
    }
  }

  private func headline(
    _ value: String, caption: String, punctuality: Punctuality?
  ) -> some View {
    VStack(spacing: 2) {
      Text(verbatim: value)
        .font(.system(size: 52, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .contentTransition(.numericText(countsDown: true))
        .animation(.smooth, value: value)

      HStack(spacing: 6) {
        Text(verbatim: caption)
          .foregroundStyle(.secondary)

        if let punctuality {
          HStack(spacing: 5) {
            if let tint = punctuality.tint {
              Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
            }

            Text(verbatim: punctuality.summary)
              .fontWeight(.semibold)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 2)
          .background(.white.opacity(0.18), in: .capsule)
        }
      }
      .font(.subheadline)
    }
    .frame(maxWidth: .infinity)
  }

  private func endpoint(
    _ endpoint: Schedule.Endpoint, alignment: HorizontalAlignment
  ) -> some View {
    VStack(alignment: alignment, spacing: 2) {
      Text(verbatim: endpoint.airportCode)
        .font(.system(size: 24, weight: .bold, design: .rounded))

      if let city = endpoint.city {
        Text(verbatim: city)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      if let current = endpoint.current {
        HStack(spacing: 4) {
          Text(verbatim: time(current, at: endpoint))

          if let scheduled = endpoint.scheduled, scheduled != current {
            Text(verbatim: time(scheduled, at: endpoint))
              .strikethrough()
              .foregroundStyle(.tertiary)
          }
        }
        .font(.caption.weight(.medium))
        .monospacedDigit()
      }
    }
    .help(endpoint.name ?? endpoint.airportCode)
  }

  private func readings(_ telemetry: Telemetry, at now: Date) -> some View {
    let degrees = telemetry.heading.converted(to: .degrees).value

    return HStack(alignment: .top, spacing: 12) {
      reading(
        "Altitude", symbol: "arrow.up.to.line",
        value: localized(telemetry.altitude).formatted(whole(.asProvided)))
      reading(
        "Speed", symbol: "gauge.with.dots.needle.67percent",
        value: telemetry.groundSpeed.formatted(whole(.general)))
      reading(
        "Heading", symbol: "location.north.line.fill",
        value: "\(Int(degrees.rounded()) % 360)° \(telemetry.headingPoint)",
        rotation: degrees)
      reading(
        "To Go", symbol: "point.topleft.down.to.point.bottomright.curvepath",
        value: telemetry.distance(to: schedule.destination)?
          .formatted(whole(.road)) ?? "—")
    }
    .opacity(telemetry.isStale(at: now) ? 0.5 : 1)
    .help(
      "Position from the flight tracker at \(telemetry.observedDatetime.formatted(clock))"
    )
  }

  private func reading(
    _ label: String, symbol: String, value: String, rotation: Double = 0
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .rotationEffect(.degrees(rotation))

        Text(verbatim: label)
      }
      .font(.caption.weight(.medium))
      .foregroundStyle(.secondary)

      Text(verbatim: value)
        .font(.system(.title3, design: .rounded).weight(.semibold))
        .monospacedDigit()
        .contentTransition(.numericText())
        .animation(.smooth, value: value)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private var arrival: some View {
    let destination = schedule.destination
    let facts = [
      ("Terminal", "building.2", destination.terminal),
      ("Gate", "door.left.hand.open", destination.gate),
      ("Baggage", "suitcase.rolling", destination.baggageClaim),
    ].compactMap { label, symbol, value in value.map { (label, symbol, $0) } }

    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: "Arriving at")
          .font(.caption)
          .foregroundStyle(.secondary)

        Text(verbatim: destination.name ?? destination.airportCode)
          .font(.headline)
          .lineLimit(1)
      }

      if !facts.isEmpty {
        HStack(alignment: .top, spacing: 12) {
          ForEach(facts, id: \.0) { label, symbol, value in
            VStack(alignment: .leading, spacing: 3) {
              Label(label, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)

              Text(verbatim: value)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }

      if let forecast = flight.forecast {
        weather(forecast)
      }
    }
  }

  private func weather(_ forecast: Forecast) -> some View {
    HStack(alignment: .center, spacing: 14) {
      if let current = forecast.current {
        HStack(spacing: 10) {
          sky(current.skyCode)
            .font(.system(size: 28))

          VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: current.temperature.map(degrees) ?? "—")
              .font(.system(.title2, design: .rounded).weight(.semibold))
              .monospacedDigit()

            if let summary = current.summary {
              Text(verbatim: summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
        }
        .fixedSize()
      }

      if forecast.current != nil, !forecast.days.isEmpty {
        Divider().frame(height: 44)
      }

      HStack(spacing: 0) {
        ForEach(Array(forecast.days.enumerated()), id: \.offset) { _, day in
          VStack(spacing: 3) {
            Text(verbatim: day.weekday ?? "—")
              .font(.caption2.weight(.medium))
              .foregroundStyle(.secondary)

            sky(day.skyCode)
              .font(.callout)
              .frame(height: 18)

            Text(verbatim: day.high.map(degrees) ?? "—")
              .font(.caption.weight(.semibold))

            Text(verbatim: day.low.map(degrees) ?? "—")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
          .monospacedDigit()
          .frame(maxWidth: .infinity)
        }
      }
    }
  }

  // Multicolor clouds are white and vanish on a light window
  private func sky(_ code: Int?) -> some View {
    let symbol = skySymbol(code)
    let isPlainCloud = ["cloud.fill", "cloud.fog.fill", "cloud", "wind"]
      .contains(symbol)

    return Image(systemName: symbol)
      .symbolRenderingMode(isPlainCloud ? .hierarchical : .multicolor)
      .foregroundStyle(.secondary)
  }

  private func footer(at now: Date) -> some View {
    HStack(spacing: 8) {
      if flight.isSandboxed {
        Label("Sign in to United Wi-Fi", systemImage: "wifi.exclamationmark")
          .foregroundStyle(.orange)
      } else {
        Label("Starlink", systemImage: "wifi")
      }

      Spacer(minLength: 8)

      status(at: now)
    }
    .font(.caption)
    .foregroundStyle(.secondary)
  }

  @ViewBuilder
  private func status(at now: Date) -> some View {
    if store.isLoading {
      ProgressView().controlSize(.mini)
    } else if let failure = store.failure {
      Label("Couldn't refresh", systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange)
        .help("\(failure.title): \(failure.detail)")
    } else if let telemetry = flight.telemetry, telemetry.isStale(at: now) {
      Text(
        verbatim:
          "Position from \(telemetry.observedDatetime.formatted(clock))")
    } else if flight.telemetry == nil {
      Text(verbatim: "No live position")
    } else if let fetched = store.fetchedDatetime {
      Text(verbatim: "Updated \(fetched.formatted(clock))")
    }
  }
}

private struct SkyGradient: View {
  let daylight: Daylight

  enum Daylight {
    case day, twilight, night
  }

  var body: some View {
    LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
  }

  private var colors: [Color] {
    switch daylight {
    case .day:
      [
        Color(red: 0.11, green: 0.33, blue: 0.70),
        Color(red: 0.36, green: 0.62, blue: 0.90),
      ]
    case .twilight:
      [
        Color(red: 0.20, green: 0.16, blue: 0.40),
        Color(red: 0.78, green: 0.42, blue: 0.40),
      ]
    case .night:
      [
        Color(red: 0.03, green: 0.05, blue: 0.14),
        Color(red: 0.11, green: 0.16, blue: 0.36),
      ]
    }
  }
}

private struct FlightPath: View {
  let progress: Double
  let tint: Color

  var body: some View {
    GeometryReader { geometry in
      let size = geometry.size
      let start = CGPoint(x: 6, y: size.height - 6)
      let end = CGPoint(x: size.width - 6, y: size.height - 6)
      let control = CGPoint(x: size.width / 2, y: -size.height * 0.55)
      let clamped = min(max(progress, 0), 1)
      let plane = point(at: clamped, start, control, end)
      let tangent = slope(at: clamped, start, control, end)

      ZStack {
        curve(0, 1, start, control, end)
          .stroke(
            tint.opacity(0.35),
            style: StrokeStyle(lineWidth: 1.5, dash: [3, 4]))

        curve(0, clamped, start, control, end)
          .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))

        Circle().fill(tint).frame(width: 7, height: 7).position(start)
        Circle().strokeBorder(tint.opacity(0.5), lineWidth: 1.5)
          .frame(width: 8, height: 8).position(end)

        Image(systemName: "airplane")
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.primary)
          .rotationEffect(.radians(atan2(tangent.y, tangent.x)))
          .position(plane)
      }
    }
  }

  private func curve(
    _ from: Double, _ to: Double, _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint
  ) -> Path {
    Path { path in
      let steps = 48
      path.move(to: point(at: from, p0, p1, p2))
      guard to > from else { return }

      for step in 1...steps {
        let t = from + (to - from) * Double(step) / Double(steps)
        path.addLine(to: point(at: t, p0, p1, p2))
      }
    }
  }

  private func point(
    at t: Double, _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint
  ) -> CGPoint {
    let u = 1 - t
    return CGPoint(
      x: u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
      y: u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y)
  }

  private func slope(
    at t: Double, _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint
  ) -> CGPoint {
    CGPoint(
      x: 2 * (1 - t) * (p1.x - p0.x) + 2 * t * (p2.x - p1.x),
      y: 2 * (1 - t) * (p1.y - p0.y) + 2 * t * (p2.y - p1.y))
  }
}

extension StarlinkFlight {
  fileprivate var stage: String {
    if schedule.isArrived { return "Arrived" }
    if let phase = telemetry?.phase { return phase.label }
    if isDeparted { return "In Flight" }
    return "Scheduled"
  }
}

extension Telemetry.Phase {
  fileprivate var label: String {
    switch self {
    case .taxiOut: "Taxiing"
    case .takeoff: "Taking Off"
    case .climb: "Climbing"
    case .cruise: "Cruising"
    case .descent: "Descending"
    case .approach: "On Approach"
    case .landing: "Landing"
    case .taxiIn: "Taxiing to Gate"
    case .other(let raw): raw.replacingOccurrences(of: "-", with: " ")
    }
  }
}

extension Punctuality {
  fileprivate var summary: String {
    guard let delayMinutes else { return description }
    guard delayMinutes != 0 else { return "On time" }

    let span = Duration.seconds(abs(delayMinutes) * 60).formatted(hoursMinutes)
    return delayMinutes < 0 ? "\(span) early" : "\(span) late"
  }

  fileprivate var tint: Color? {
    guard let delayMinutes else { return nil }
    return delayMinutes > 0 ? .orange : .green
  }
}

// The feed can't tell a 737-900 from a -900ER
private func aircraftName(_ code: String) -> String {
  switch code.uppercased() {
  case "A319": "Airbus A319"
  case "A320": "Airbus A320"
  case "A321": "Airbus A321"
  case "A21N": "Airbus A321neo"
  case "BCS1": "Airbus A220-100"
  case "BCS3": "Airbus A220-300"
  case "B737": "Boeing 737-700"
  case "B738": "Boeing 737-800"
  case "B739": "Boeing 737-900"
  case "B37M": "Boeing 737 MAX 7"
  case "B38M": "Boeing 737 MAX 8"
  case "B39M": "Boeing 737 MAX 9"
  case "B3XM": "Boeing 737 MAX 10"
  case "B752": "Boeing 757-200"
  case "B753": "Boeing 757-300"
  case "B763": "Boeing 767-300ER"
  case "B764": "Boeing 767-400ER"
  case "B772": "Boeing 777-200"
  case "B77W": "Boeing 777-300ER"
  case "B788": "Boeing 787-8"
  case "B789": "Boeing 787-9"
  case "B78X": "Boeing 787-10"
  case "E170": "Embraer 170"
  case "E75L", "E75S": "Embraer 175"
  case "CRJ2": "Bombardier CRJ200"
  case "CRJ7": "Bombardier CRJ700"
  case "CRJ9": "Bombardier CRJ900"
  case "E145": "Embraer ERJ 145"
  default: code
  }
}

// The Weather Company icon codes
private func skySymbol(_ code: Int?) -> String {
  switch code {
  case 0, 1, 2, 3, 4, 37, 38, 39, 45, 47: "cloud.bolt.rain.fill"
  case 5, 6, 7, 8, 10, 17, 18, 35: "cloud.sleet.fill"
  case 9: "cloud.drizzle.fill"
  case 11, 12, 40: "cloud.rain.fill"
  case 13, 14, 15, 16, 41, 42, 43, 46: "cloud.snow.fill"
  case 19, 20, 21, 22: "cloud.fog.fill"
  case 23, 24: "wind"
  case 25: "thermometer.snowflake"
  case 26: "cloud.fill"
  case 27, 29: "cloud.moon.fill"
  case 28, 30, 44: "cloud.sun.fill"
  case 31, 33: "moon.stars.fill"
  case 32, 34, 36: "sun.max.fill"
  default: "cloud"
  }
}

private func whole<UnitType: Dimension>(
  _ usage: MeasurementFormatUnitUsage<UnitType>
) -> Measurement<UnitType>.FormatStyle {
  .measurement(
    width: .abbreviated, usage: usage,
    numberFormatStyle: .number.precision(.fractionLength(0)))
}

private func degrees(_ temperature: Measurement<UnitTemperature>) -> String {
  temperature.formatted(
    .measurement(
      width: .narrow, usage: .weather,
      numberFormatStyle: .number.precision(.fractionLength(0))))
}

private func localized(_ altitude: Measurement<UnitLength>)
  -> Measurement<UnitLength>
{
  Locale.current.measurementSystem == .metric
    ? altitude.converted(to: .meters) : altitude.converted(to: .feet)
}

private func time(_ date: Date, at endpoint: Schedule.Endpoint) -> String {
  var style = clock
  style.timeZone = endpoint.timeZone ?? .current
  return date.formatted(style)
}

private let clock = Date.FormatStyle.dateTime.hour().minute()
private let hoursMinutes = Duration.UnitsFormatStyle(
  allowedUnits: [.hours, .minutes], width: .narrow)

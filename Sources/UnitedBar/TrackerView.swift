import AppKit
import SwiftUI

struct MenuBarLabel: View {
  let store: FlightStore

  var body: some View {
    HStack(spacing: 8) {
      marker

      if let flight = store.flight {
        Text(verbatim: summary(for: flight, at: Date()))
      }

      if store.flight?.isOffline == true {
        Image(systemName: "wifi.slash")
      }
    }
    .task { store.startPolling() }
  }

  // SF Symbols has no slashed airplane, so borrow the slash the others use.
  private var marker: some View {
    ZStack {
      Image(systemName: "airplane")

      if store.failure != nil {
        Image(systemName: "line.diagonal")
      }
    }
  }

  private func summary(for flight: Flight, at now: Date) -> String {
    let schedule = flight.schedule
    let route = [schedule.origin.airportCode, schedule.destination.airportCode]
      .filter { !$0.isEmpty }
      .joined(separator: " → ")

    return [
      route.isEmpty ? schedule.callSign : route,
      flight.timeRemaining(at: now).map(countdownText),
    ]
    .compactMap { $0 }
    .filter { !$0.isEmpty }
    .joined(separator: " ")
  }
}

struct TrackerView: View {
  let store: FlightStore

  var body: some View {
    if case .starlink(let flight) = store.flight {
      StarlinkView(flight: flight, store: store)
    } else {
      VStack(alignment: .leading, spacing: 16) {
        content
        footer
      }
      .padding(16)
      .frame(width: store.flight == nil ? 320 : 440)
    }
  }

  @ViewBuilder
  private var content: some View {
    if case .legacy(let session) = store.flight {
      FlightPanel(session: session, aircraftImageData: store.aircraftImageData)
    } else if let failure = store.failure {
      placeholder {
        icon(failure)
          .font(.system(size: 26, weight: .medium))
          .symbolRenderingMode(.hierarchical)
          .foregroundStyle(.secondary)

        Text(verbatim: failure.title)
          .font(.system(size: 15, weight: .semibold, design: .rounded))

        Text(verbatim: failure.detail)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
    } else {
      placeholder {
        ProgressView().controlSize(.small)

        Text(verbatim: "Looking for your flight")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  private func icon(_ failure: FlightStore.Failure) -> some View {
    switch failure {
    case .notConnected:
      ZStack {
        Image(systemName: "airplane")
        Image(systemName: "line.diagonal")
      }
    case .noFlight: Image(systemName: "airplane.departure")
    case .unreadable, .portal: Image(systemName: "exclamationmark.triangle")
    case .offline: Image(systemName: "network.slash")
    }
  }

  private func placeholder(
    @ViewBuilder _ body: () -> some View
  ) -> some View {
    VStack(spacing: 8) {
      body()
    }
    .frame(maxWidth: .infinity, minHeight: 132)
    .padding(.horizontal, 18)
  }

  private var footer: some View {
    HStack(spacing: 8) {
      if store.isLoading {
        ProgressView().controlSize(.mini)
      } else if let fetchedDatetime = store.fetchedDatetime {
        Text(verbatim: "Updated \(fetchedDatetime.formatted(clock))")
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
      }

      Spacer()

      Button("Refresh") { Task { await store.refresh() } }
        .disabled(store.isLoading)

      Button("Quit") { NSApp.terminate(nil) }
        .keyboardShortcut("q")
    }
    .buttonStyle(.plain)
    .font(.system(size: 12))
    .foregroundStyle(.secondary)
  }
}

private struct FlightPanel: View {
  let session: SessionData
  let aircraftImageData: Data?

  private var schedule: Schedule { session.schedule }
  private var info: FlightInfo { session.flight }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      identity
      countdown
      route
      LegacyReadout(session: session)
    }
  }

  private var identity: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(verbatim: schedule.callSign)
        .font(.system(size: 18, weight: .bold, design: .rounded))

      Text(verbatim: equipment)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)

      Spacer()

      if !info.statusPhase.isEmpty {
        Text(verbatim: info.statusPhase)
          .font(.system(size: 11, weight: .semibold))
          .padding(.horizontal, 10)
          .padding(.vertical, 4)
          .glassCapsule(tint: accent)
      }
    }
  }

  @ViewBuilder
  private var render: some View {
    if let aircraftImageData, let image = NSImage(data: aircraftImageData) {
      Image(nsImage: image)
        .resizable()
        .scaledToFit()
    } else {
      Image(systemName: "airplane")
        .font(.system(size: 30))
        .foregroundStyle(.quaternary)
    }
  }

  private var countdown: some View {
    HStack(alignment: .center, spacing: 12) {
      remaining
      Spacer(minLength: 8)
      render.frame(width: 172, height: 54)
    }
  }

  private var remaining: some View {
    let remaining = info.timeRemaining
    let isOverdue = remaining.map { $0 < .zero } ?? false

    return VStack(alignment: .leading, spacing: 0) {
      Text(verbatim: isOverdue ? "Overdue" : "Remaining")
        .font(.system(size: 10, weight: .bold))
        .foregroundStyle(.tertiary)
        .textCase(.uppercase)

      Text(verbatim: remaining.map(countdownText) ?? "—")
        .font(.system(size: 34, weight: .bold, design: .rounded))
        .monospacedDigit()
        .contentTransition(.numericText())
        .animation(.snappy, value: remaining)

      HStack(spacing: 5) {
        if let arrival = schedule.destination.current {
          Text(
            verbatim:
              "Arrives \(time(arrival, at: schedule.destination))"
          )
          .foregroundStyle(.secondary)
        }

        if let delay = schedule.arrivalDelay, delay > .zero {
          Text(verbatim: "· \(delay.formatted(hoursMinutes)) late")
            .foregroundStyle(.orange)
        } else if let delay = schedule.arrivalDelay, delay < .zero {
          let early = Duration.zero - delay

          Text(verbatim: "· \(early.formatted(hoursMinutes)) early")
            .foregroundStyle(.green)
        }
      }
      .font(.system(size: 13, weight: .medium))
    }
  }

  private var route: some View {
    VStack(spacing: 8) {
      HStack(spacing: 12) {
        Text(verbatim: schedule.origin.airportCode)
        routeBar
        Text(verbatim: schedule.destination.airportCode)
      }
      .font(.system(size: 17, weight: .semibold, design: .rounded))

      HStack(alignment: .top) {
        endpoint(schedule.origin, alignment: .leading)
        Spacer(minLength: 12)
        endpoint(schedule.destination, alignment: .trailing)
      }
    }
  }

  private var routeBar: some View {
    let progress = info.progress

    return GeometryReader { geometry in
      let width = geometry.size.width
      let flown = min(max(width * progress, 0), width)

      ZStack(alignment: .leading) {
        Capsule()
          .fill(.quaternary)
          .frame(height: 4)

        Capsule()
          .fill(
            LinearGradient(
              colors: [accent.opacity(0.45), accent],
              startPoint: .leading, endPoint: .trailing)
          )
          .frame(width: flown, height: 4)

        Image(systemName: "airplane")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.primary)
          .offset(x: min(max(flown - 8, 0), width - 16))
      }
      .frame(height: 20)
      .animation(.snappy, value: progress)
    }
    .frame(height: 20)
  }

  private func endpoint(
    _ endpoint: Schedule.Endpoint, alignment: HorizontalAlignment
  ) -> some View {
    VStack(alignment: alignment, spacing: 1) {
      HStack(spacing: 5) {
        Text(verbatim: endpoint.current.map { time($0, at: endpoint) } ?? "—")
          .font(.system(size: 14, weight: .semibold).monospacedDigit())

        if let current = endpoint.current, let scheduled = endpoint.scheduled,
          current != scheduled
        {
          Text(verbatim: time(scheduled, at: endpoint))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.tertiary)
            .strikethrough()
        }
      }

      Text(verbatim: place(endpoint))
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
  }

  private var accent: Color {
    (schedule.arrivalDelay ?? .zero) > .zero ? .orange : .accentColor
  }

  private var equipment: String {
    [info.aircraftModel, info.tailNumber]
      .filter { !$0.isEmpty }
      .joined(separator: " · ")
  }

  private func place(_ endpoint: Schedule.Endpoint) -> String {
    [
      endpoint.terminal, endpoint.concourse, endpoint.gate.map { "Gate \($0)" },
      endpoint.baggageClaim,
    ]
    .compactMap { $0 }
    .joined(separator: " · ")
  }
}

private struct LegacyReadout: View {
  let session: SessionData

  private var info: FlightInfo { session.flight }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .center, spacing: 16) {
        Grid(horizontalSpacing: 14, verticalSpacing: 11) {
          GridRow {
            Tile(
              label: "Altitude", value: rounded(altitude, usage: .asProvided))
            Tile(
              label: speed.label, value: rounded(speed.value, usage: .general))
          }
          GridRow {
            Tile(
              label: "Outside",
              value: rounded(info.airTemperature, usage: .general))
          }
        }

        Compass(title: "Wind", bearing: info.windBearing, caption: wind)
      }
      .padding(.vertical, 12)
      .padding(.horizontal, 14)
      .glassPanel()
      .padding(.top, 8)

      connectivity
    }
  }

  private var connectivity: some View {
    let wifi = session.wifi

    return HStack(alignment: .center, spacing: 16) {
      Grid(horizontalSpacing: 14, verticalSpacing: 11) {
        GridRow {
          Tile(
            label: "Wi-Fi",
            value: wifi.vendorName.isEmpty ? "N/A" : wifi.vendorName)
          Tile(label: "Plan", value: plan(wifi))
        }
      }

      Image(systemName: wifi.connection.glyph)
        .font(.system(size: 20, weight: .medium))
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(wifi.connection.tint)
        .help(wifi.connection.summary)
    }
    .padding(.vertical, 12)
    .padding(.horizontal, 14)
    .glassPanel()
  }

  private func plan(_ wifi: SessionData.Wifi) -> String {
    guard let access = wifi.access else { return "N/A" }

    return [access.tierSummary, access.tier, access.type]
      .first { !$0.isEmpty } ?? "N/A"
  }

  private var wind: String {
    let speed = rounded(info.windSpeed, usage: .general)
    let isSilent = info.windSpeed.map { $0.value == 0 } ?? true

    guard !info.windDirection.isEmpty else {
      return isSilent ? "N/A" : speed
    }

    return "\(info.windDirection) \(speed)"
  }

  // Apparently this can be an either/or scenario
  private var speed: (label: String, value: Measurement<UnitSpeed>?) {
    guard let airSpeed = info.airSpeed, airSpeed.value > 0 else {
      return ("Ground", info.groundSpeed)
    }

    return ("Air speed", airSpeed)
  }

  private var altitude: Measurement<UnitLength>? {
    info.altitude.map(localized)
  }
}

private struct Tile: View {
  let label: String
  let value: String

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(verbatim: label.uppercased())
        .font(.system(size: 10, weight: .bold))
        .foregroundStyle(.secondary)

      Text(verbatim: value)
        .font(.system(size: 16, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .contentTransition(.numericText())
        .animation(.snappy, value: value)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct Compass: View {
  let title: String
  let bearing: Double?
  let caption: String

  var body: some View {
    VStack(spacing: 5) {
      Text(verbatim: title.uppercased())
        .font(.system(size: 10, weight: .bold))
        .foregroundStyle(.secondary)

      ZStack {
        Circle().stroke(.quaternary, lineWidth: 1)

        Text(verbatim: "N")
          .font(.system(size: 8, weight: .heavy))
          .foregroundStyle(.tertiary)
          .offset(y: -19)

        if let bearing {
          Image(systemName: "arrowtriangle.up.fill")
            .font(.system(size: 8))
            .foregroundStyle(.primary)
            .offset(y: -12)
            .rotationEffect(.degrees(bearing))
            .animation(.snappy, value: bearing)
        }
      }
      .frame(width: 46, height: 46)

      Text(verbatim: caption)
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
    .frame(width: 84)
  }
}

extension Flight {
  fileprivate var isOffline: Bool {
    switch self {
    case .legacy(let session): !session.wifi.isAvailable
    case .starlink(let flight): flight.isSandboxed
    }
  }
}

extension SessionData.Wifi.Connection {
  fileprivate var summary: String {
    switch self {
    case .unavailable: "Not on this flight"
    case .offline: "Offline"
    case .signIn: "Sign in"
    case .purchase: "Purchase"
    case .connected: "Connected"
    }
  }

  fileprivate var glyph: String {
    switch self {
    case .unavailable, .offline: "wifi.slash"
    case .signIn: "person.crop.circle.badge.exclamationmark"
    case .purchase: "creditcard"
    case .connected: "wifi"
    }
  }

  fileprivate var tint: Color {
    switch self {
    case .unavailable, .offline: .secondary
    case .signIn, .purchase: .orange
    case .connected: .green
    }
  }
}

extension FlightStore.Failure {
  var title: String {
    switch self {
    case .notConnected: "Not on a flight"
    case .noFlight: "No flight yet"
    case .unreadable: "Unexpected portal data"
    case .portal: "Portal error"
    case .offline: "Can't reach the portal"
    }
  }

  var detail: String {
    switch self {
    case .notConnected:
      "Join Unitedwifi.com on board and this fills in on its own."
    case .noFlight:
      "The portal is up but hasn't published a flight for this aircraft."
    case .unreadable:
      "The portal answered with something this build can't read. Check the log."
    case .portal(let status):
      "United's onboard portal answered HTTP \(status). Retrying."
    case .offline(let reason): reason
    }
  }
}

private func rounded<UnitType: Dimension>(
  _ value: Measurement<UnitType>?, usage: MeasurementFormatUnitUsage<UnitType>
) -> String {
  guard let value else {
    return "N/A"
  }

  return value.formatted(
    .measurement(
      width: .abbreviated, usage: usage,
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

private func countdownText(_ remaining: Duration) -> String {
  guard remaining < .zero else { return remaining.formatted(hoursMinutes) }
  return "-" + (.zero - remaining).formatted(hoursMinutes)
}

private let clock = Date.FormatStyle.dateTime.hour().minute()
private let hoursMinutes = Duration.UnitsFormatStyle(
  allowedUnits: [.hours, .minutes], width: .narrow)

extension View {
  @ViewBuilder
  fileprivate func glassCapsule(tint: Color) -> some View {
    if #available(macOS 26, *) {
      glassEffect(.regular.tint(tint.opacity(0.35)), in: .capsule)
    } else {
      background(tint.opacity(0.18), in: .capsule)
    }
  }

  @ViewBuilder
  fileprivate func glassPanel() -> some View {
    if #available(macOS 26, *) {
      glassEffect(.regular, in: .rect(cornerRadius: 14))
    } else {
      background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 14))
    }
  }
}

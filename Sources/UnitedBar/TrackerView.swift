import AppKit
import SwiftUI

struct MenuBarLabel: View {
  let store: FlightStore

  var body: some View {
    HStack(spacing: 8) {
      marker

      if let flight = store.flight {
        Text(verbatim: summary(for: flight, at: store.now))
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
    Group {
      if let flight = store.flight {
        FlightView(flight: flight, store: store)
      } else {
        VStack(alignment: .leading, spacing: 16) {
          content
          footer
        }
        .padding(16)
        .frame(width: 320)
      }
    }
    // The panel is the only window, and it stays alive between openings
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSWindow.didBecomeKeyNotification)
    ) { _ in store.refreshIfStale() }
  }

  @ViewBuilder
  private var content: some View {
    if let failure = store.failure {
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

      Button("Refresh") { store.refreshNow() }
        .disabled(store.isLoading)

      Button("Quit") { NSApp.terminate(nil) }
        .keyboardShortcut("q")
    }
    .buttonStyle(.plain)
    .font(.system(size: 12))
    .foregroundStyle(.secondary)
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

private func countdownText(_ remaining: Duration) -> String {
  guard remaining < .zero else { return remaining.formatted(hoursMinutes) }
  return "-" + (.zero - remaining).formatted(hoursMinutes)
}

private let clock = Date.FormatStyle.dateTime.hour().minute()
private let hoursMinutes = Duration.UnitsFormatStyle(
  allowedUnits: [.hours, .minutes], width: .narrow)

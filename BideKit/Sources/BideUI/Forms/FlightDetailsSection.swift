import SwiftUI
import BideKit

/// The flight fields of a plan: the flight number and day, how the traveller
/// gets to the departure airport and from the arrival one, and whether they
/// wait for a bag.
///
/// The trip to the airport is not asked about when the user is already at
/// one, nor the trip from it when the destination is at one; either can be
/// asked for anyway if the guess is wrong.
public struct FlightDetailsSection: View {

    @Binding private var flight: FlightDraft
    private let meetingAt: Date?
    private let destination: Destination?
    private let context: FlightFormContext?

    @State private var editingDate = false
    /// Set when the user asks about a trip the context said wasn't needed.
    @State private var asksAccess = false
    @State private var asksEgress = false

    public init(
        flight: Binding<FlightDraft>,
        meetingAt: Date?,
        destination: Destination?,
        context: FlightFormContext?
    ) {
        self._flight = flight
        self.meetingAt = meetingAt
        self.destination = destination
        self.context = context
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            numberAndDay

            if showsAccess {
                modeQuestion("Getting to the airport", selection: accessMode)
            } else {
                skipped("You're at the airport", ask: "Not yet?") {
                    asksAccess = true
                    flight.accessMode = .driving
                }
            }

            if showsEgress {
                modeQuestion("Leaving the airport", selection: egressMode)
            } else {
                skipped("Meeting at the airport", ask: "Going further?") {
                    asksEgress = true
                    flight.egressMode = .driving
                }
            }

            Toggle(isOn: $flight.checkedBag) {
                Text("Checking a bag")
                    .font(BideFont.body)
                    .foregroundStyle(BideColor.primaryText)
            }
            .tint(BideColor.primaryText)
        }
        .animation(.easeOut(duration: 0.18), value: showsAccess)
        .animation(.easeOut(duration: 0.18), value: showsEgress)
        .task { await context?.checkPosition() }
        .task(id: destination) { await context?.check(destination: destination) }
        .onChange(of: context?.isAtAirport) { _, atAirport in
            if atAirport == true, !asksAccess { flight.accessMode = nil }
        }
        .onChange(of: context?.destinationIsAtAirport) { _, atAirport in
            if atAirport == true, !asksEgress {
                flight.egressMode = nil
            } else if atAirport == false, flight.egressMode == nil {
                flight.egressMode = .driving
            }
        }
        .sheet(isPresented: $editingDate) {
            SchedulePicker(
                scheduledFor: $flight.departureDate,
                components: .date,
                title: "Departs",
                offersASAP: false
            )
        }
    }

    // MARK: - Number and day

    private var numberAndDay: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    BideFieldLabel("Flight")
                    TextField(
                        "",
                        text: $flight.number,
                        prompt: Text("UA 123").foregroundColor(BideColor.secondaryText)
                    )
                    .font(BideFont.prompt)
                    .foregroundStyle(BideColor.primaryText)
                    .bideCodeInput()
                    .padding(.horizontal, 14)
                    .frame(height: BideMetrics.controlHeight)
                    .background(BideColor.control, in: Capsule())
                }

                VStack(alignment: .leading, spacing: 6) {
                    BideFieldLabel("Departs")
                    BideChip(emphasis: .subtle) {
                        editingDate = true
                    } label: {
                        Text(BideFormat.day(flight.departureDay(meetingAt: meetingAt)))
                    }
                }
            }

            if !flight.number.trimmingCharacters(in: .whitespaces).isEmpty, FlightNumber(flight.number) == nil {
                Text("The airline's code and the number, like UA 123.")
                    .font(BideFont.caption)
                    .foregroundStyle(BideColor.secondaryText)
            }
        }
    }

    // MARK: - Getting there and away

    private var showsAccess: Bool { asksAccess || context?.isAtAirport != true }
    private var showsEgress: Bool { asksEgress || context?.destinationIsAtAirport != true }

    private var accessMode: Binding<TravelMode> {
        Binding(
            get: { flight.accessMode ?? .driving },
            set: { flight.accessMode = $0 }
        )
    }

    private var egressMode: Binding<TravelMode> {
        Binding(
            get: { flight.egressMode ?? .driving },
            set: { flight.egressMode = $0 }
        )
    }

    private func modeQuestion(_ title: String, selection: Binding<TravelMode>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            BideFieldLabel(title)
            TravelModeRow(selection: selection, modes: TravelMode.ground, size: BideMetrics.modeButtonSize * 0.85)
        }
        .transition(.opacity)
    }

    private func skipped(_ text: String, ask: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .font(BideFont.caption)
                .foregroundStyle(BideColor.secondaryText)
            Button(ask, action: action)
                .font(BideFont.caption)
                .foregroundStyle(BideColor.primaryText)
                .buttonStyle(.plain)
        }
        .transition(.opacity)
    }
}

#Preview {
    @Previewable @State var flight = FlightDraft(number: "UA 123")

    return FlightDetailsSection(flight: $flight, meetingAt: nil, destination: nil, context: nil)
        .padding(BideMetrics.gutter)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .bideBackground()
        .preferredColorScheme(.dark)
}

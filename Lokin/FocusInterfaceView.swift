import SwiftUI
import UniformTypeIdentifiers

struct FocusInterfaceView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var engine = FocusEngineManager()
    @State private var presentFilePicker = false
    @State private var originalScreenBrightness: CGFloat?

    private var stateTitle: String {
        if engine.pickupDetected {
            return "BREACH DETECTED"
        }

        if engine.isMonitoring {
            return engine.isFaceDownArmed ? "MONITORING ACTIVE" : "WAITING FACE-DOWN"
        }

        return "IDLE"
    }

    private var stateColor: Color {
        if engine.pickupDetected {
            return .red
        }

        if engine.isMonitoring {
            return engine.isFaceDownArmed ? .green : .orange
        }

        return .blue
    }

    private var stateSymbol: String {
        if engine.pickupDetected {
            return "alarm.fill"
        }

        if engine.isMonitoring {
            return "iphone"
        }

        return "iphone"
    }

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 10) {
                Text("Focus State")
                    .font(.caption)
                    .tracking(1.5)
                    .foregroundColor(.secondary)

                Text(stateTitle)
                    .font(.title2.weight(.bold))
                    .foregroundColor(stateColor)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .background(Color(uiColor: .secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Spacer(minLength: 12)

            Image(systemName: stateSymbol)
                .font(.system(size: 92, weight: .semibold))
                .foregroundColor(stateColor)
                .scaleEffect(engine.isMonitoring ? 1.04 : 1)
                .animation(.easeInOut, value: engine.isMonitoring)
                .animation(.easeInOut, value: engine.pickupDetected)

            Text(statusMessage)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)

            if let latestGravityZ = engine.latestGravityZ {
                Text("Gravity Z: \(latestGravityZ, specifier: "%.2f")")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }

            if let latestAccelerationMagnitude = engine.latestAccelerationMagnitude {
                Text("Motion: \(latestAccelerationMagnitude, specifier: "%.2f")G")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 16) {
                Label("\(engine.pickupCountThisSession)", systemImage: "hand.raised.fill")
                Label("\(engine.totalPickupCount)", systemImage: "sum")
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.secondary)

            if let message = engine.lastErrorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                Label("Alarm Sound", systemImage: "music.note.list")
                    .font(.footnote)
                    .foregroundColor(.secondary)

                Spacer(minLength: 8)

                Picker("Alarm Sound", selection: $engine.selectedAudioID) {
                    ForEach(engine.audioOptions) { option in
                        Text(option.displayName)
                            .tag(option.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity)

            VStack(spacing: 12) {
                Button {
                    presentFilePicker = true
                } label: {
                    Label("Upload Custom Alarm Sound", systemImage: "doc.badge.plus")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(.bordered)
                .disabled(engine.isMonitoring)

                Button {
                    if engine.isMonitoring {
                        engine.stopMonitoring()
                    } else {
                        engine.startFaceDownMonitoring()
                    }
                } label: {
                    Label(engine.isMonitoring ? "Cancel Tracking" : "Engage Focus Block",
                          systemImage: engine.isMonitoring ? "stop.fill" : "play.fill")
                        .font(.headline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .overlay {
            if engine.pickupDetected {
                FocusBreachOverlay(
                    gravityZ: engine.latestGravityZ,
                    accelerationMagnitude: engine.latestAccelerationMagnitude,
                    pickupCountThisSession: engine.pickupCountThisSession,
                    totalPickupCount: engine.totalPickupCount
                )
            }
        }
        .fileImporter(
            isPresented: $presentFilePicker,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let selectedTrack = urls.first else { return }
                engine.ingestUserAudio(from: selectedTrack)
            case .failure(let error):
                engine.lastErrorMessage = "File selection failed: \(error.localizedDescription)"
            }
        }
        .onChange(of: engine.isMonitoring) { isMonitoring in
            applyScreenState(isMonitoring: isMonitoring, isAlerting: engine.pickupDetected)
        }
        .onChange(of: engine.pickupDetected) { pickupDetected in
            applyScreenState(isMonitoring: engine.isMonitoring, isAlerting: pickupDetected)
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                engine.appDidBecomeActive()
            case .background:
                engine.appDidEnterBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .onDisappear {
            restoreScreenState()
        }
    }

    private var statusMessage: String {
        if engine.pickupDetected {
            return "Place the phone face-down again to stop the alarm and keep tracking."
        }

        if engine.isMonitoring && engine.isFaceDownArmed {
            return "Armed. Leave the phone face-down."
        }

        if engine.isMonitoring {
            return "Place the phone face-down to arm monitoring."
        }

        return "Default alarm is ready. Upload a custom sound any time, or start monitoring now."
    }

    private func applyScreenState(isMonitoring: Bool, isAlerting: Bool) {
        UIApplication.shared.isIdleTimerDisabled = isMonitoring

        if isMonitoring && !isAlerting {
            if originalScreenBrightness == nil {
                originalScreenBrightness = UIScreen.main.brightness
            }

            UIScreen.main.brightness = 0.01
        } else {
            restoreBrightness()
        }
    }

    private func restoreScreenState() {
        UIApplication.shared.isIdleTimerDisabled = false
        restoreBrightness()
    }

    private func restoreBrightness() {
        if let originalScreenBrightness {
            UIScreen.main.brightness = originalScreenBrightness
            self.originalScreenBrightness = nil
        }
    }
}

private struct FocusBreachOverlay: View {
    let gravityZ: Double?
    let accelerationMagnitude: Double?
    let pickupCountThisSession: Int
    let totalPickupCount: Int

    var body: some View {
        ZStack {
            Color.red
                .ignoresSafeArea()

            VStack(spacing: 18) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 64, weight: .bold))

                Text("Put The Phone Down")
                    .font(.largeTitle.weight(.black))
                    .multilineTextAlignment(.center)

                Text("Return it face-down to silence the alert and continue tracking.")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                VStack(spacing: 4) {
                    Text("Session pickups: \(pickupCountThisSession)")
                    Text("Total pickups: \(totalPickupCount)")

                    if let gravityZ {
                        Text("Gravity Z: \(gravityZ, specifier: "%.2f")")
                    }

                    if let accelerationMagnitude {
                        Text("Motion: \(accelerationMagnitude, specifier: "%.2f")G")
                    }
                }
                .font(.caption.monospacedDigit())
                .opacity(0.85)
            }
            .foregroundColor(.white)
            .padding(28)
        }
    }
}

struct FocusInterfaceView_Previews: PreviewProvider {
    static var previews: some View {
        FocusInterfaceView()
    }
}

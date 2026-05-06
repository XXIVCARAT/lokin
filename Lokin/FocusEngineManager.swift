import ActivityKit
import AVFoundation
import Combine
import CoreMotion
import Foundation
import MediaPlayer
import UniformTypeIdentifiers
import UserNotifications
import UIKit

struct AudioOption: Identifiable, Hashable {
    let id: String
    let displayName: String
}

final class FocusEngineManager: ObservableObject {
    private let motionManager = CMMotionManager()
    private static let selectedAudioIDKey = "selected_alarm_audio_id"
    private static let generatedDefaultAudioID = "generated.default_alarm"
    private static let customAudioID = "custom.uploaded_alarm"
    private var alertAudioPlayer: AVAudioPlayer?
    private var silentAudioPlayer: AVAudioPlayer?
    private var alertAudioURL: URL?
    private var alertResumeTime: TimeInterval = 0
    private var audioInterruptionObserver: NSObjectProtocol?
    private var appTerminationObserver: NSObjectProtocol?
    private var shouldResumeAlertAfterInterruption = false

    @Published var isMonitoring = false
    @Published var isFaceDownArmed = false
    @Published var pickupDetected = false
    @Published var savedAudioFileName: String?
    @Published var lastErrorMessage: String?
    @Published var latestGravityZ: Double?
    @Published var latestAccelerationMagnitude: Double?
    @Published var pickupCountThisSession = 0
    @Published var totalPickupCount = 0
    @Published var selectedAudioID: String {
        didSet {
            UserDefaults.standard.set(selectedAudioID, forKey: Self.selectedAudioIDKey)
            resetAlertAudioPayload()

            if pickupDetected {
                executeAudioPayload()
            }
        }
    }

    var audioDisplayName: String {
        audioOptions.first { $0.id == effectiveSelectedAudioID }?.displayName ?? generatedDefaultAudioDisplayName
    }

    var audioOptions: [AudioOption] {
        var options = [
            AudioOption(id: Self.generatedDefaultAudioID, displayName: generatedDefaultAudioDisplayName)
        ]

        options.append(contentsOf: bundledDefaultAudioURLs.map {
            AudioOption(id: bundledAudioID(for: $0), displayName: audioDisplayName(for: $0))
        })

        if customAudioURL != nil {
            options.append(
                AudioOption(
                    id: Self.customAudioID,
                    displayName: "Custom: \(savedAudioFileName ?? "Uploaded Alarm")"
                )
            )
        }

        return options
    }

    private let audioUrlKey = "custom_user_audio_path"
    private let displayNameKey = "custom_user_audio_display_name"
    private let totalPickupCountKey = "total_pickup_count"
    private let generatedDefaultAudioDisplayName = "Built-in Alarm"
    private let bundledDefaultAudioSubdirectory = "DefaultAudio"
    private let bundledDefaultAudioExtensions = ["wav", "m4a", "mp3", "caf", "aiff", "aif", "aac"]
    private let pickupThreshold = 0.7
    private let accelerometerPickupThreshold = 1.8
    private let restingAccelerationUpperBound = 1.05
    private let minimumStationaryDurationBeforeAccelerationPickup = 10.0
    private let requiredStableFaceDownSamples = 3
    private let focusSessionDuration: TimeInterval = 25 * 60
    private var stableFaceDownSamples = 0
    private var faceDownArmedAt: Date?
    private var backgroundedDuringSession = false
    private var sessionStartedAt: Date?

    init() {
        selectedAudioID = UserDefaults.standard.string(forKey: Self.selectedAudioIDKey) ?? Self.generatedDefaultAudioID
        configureAudioSession()
        configureNowPlayingControls()
        loadPersistedAudioPath()
        if !audioOptions.contains(where: { $0.id == selectedAudioID }) {
            selectedAudioID = Self.generatedDefaultAudioID
        }
        totalPickupCount = UserDefaults.standard.integer(forKey: totalPickupCountKey)
        observeAudioInterruptions()
        observeAppTermination()
        endLiveActivity()
    }

    deinit {
        if let audioInterruptionObserver {
            NotificationCenter.default.removeObserver(audioInterruptionObserver)
        }

        if let appTerminationObserver {
            NotificationCenter.default.removeObserver(appTerminationObserver)
        }
    }

    private func configureAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            report("Audio session initialization failure: \(error.localizedDescription)")
        }
    }

    private func configureNowPlayingControls() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.isEnabled = false
        commandCenter.pauseCommand.isEnabled = false
        commandCenter.togglePlayPauseCommand.isEnabled = false
        commandCenter.nextTrackCommand.isEnabled = false
        commandCenter.previousTrackCommand.isEnabled = false
        commandCenter.changePlaybackPositionCommand.isEnabled = false
    }

    func ingestUserAudio(from externalURL: URL) {
        let accessed = externalURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                externalURL.stopAccessingSecurityScopedResource()
            }
        }

        let fileManager = FileManager.default
        guard let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            report("Unable to locate the app document container.")
            return
        }

        let fileExtension = externalURL.pathExtension.isEmpty ? "audio" : externalURL.pathExtension
        let localDestinationURL = documentsDirectory.appendingPathComponent("user_alarm.\(fileExtension)")

        do {
            if fileManager.fileExists(atPath: localDestinationURL.path) {
                try fileManager.removeItem(at: localDestinationURL)
            }

            try fileManager.copyItem(at: externalURL, to: localDestinationURL)
            UserDefaults.standard.set(localDestinationURL.lastPathComponent, forKey: audioUrlKey)
            UserDefaults.standard.set(externalURL.lastPathComponent, forKey: displayNameKey)

            savedAudioFileName = externalURL.lastPathComponent
            selectedAudioID = Self.customAudioID
            lastErrorMessage = nil
            resetAlertAudioPayload()
            print("[+] Successfully sandboxed user audio track at \(localDestinationURL.path).")
        } catch {
            report("File system containment failure: \(error.localizedDescription)")
        }
    }

    private func loadPersistedAudioPath() {
        guard let fileName = UserDefaults.standard.string(forKey: audioUrlKey),
              let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }

        let completePath = documentsDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: completePath.path) else {
            UserDefaults.standard.removeObject(forKey: audioUrlKey)
            UserDefaults.standard.removeObject(forKey: displayNameKey)
            return
        }

        savedAudioFileName = UserDefaults.standard.string(forKey: displayNameKey) ?? fileName
    }

    func startFaceDownMonitoring() {
        guard motionManager.isDeviceMotionAvailable else {
            report("This device does not expose device-motion telemetry.")
            return
        }

        requestNotificationPermission { [weak self] in
            self?.sendModeActivatedNotification()
        }
        startBackgroundAudioSession()

        pickupDetected = false
        isFaceDownArmed = false
        isMonitoring = true
        lastErrorMessage = nil
        latestGravityZ = nil
        latestAccelerationMagnitude = nil
        pickupCountThisSession = 0
        stableFaceDownSamples = 0
        faceDownArmedAt = nil
        backgroundedDuringSession = false
        sessionStartedAt = Date()
        updateNowPlayingInfo()
        startLiveActivity()
        motionManager.deviceMotionUpdateInterval = 0.2
        motionManager.accelerometerUpdateInterval = 0.2
        let threshold = pickupThreshold

        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            guard let self else { return }

            if let error {
                self.report("Motion update failure: \(error.localizedDescription)")
                self.stopMonitoring()
                return
            }

            guard let motion else { return }
            let zAxisVector = motion.gravity.z
            self.latestGravityZ = zAxisVector

            if self.pickupDetected {
                if zAxisVector > threshold {
                    self.stableFaceDownSamples += 1

                    if self.stableFaceDownSamples >= self.requiredStableFaceDownSamples {
                        self.resolveBreachByReturningFaceDown()
                    }
                } else {
                    self.stableFaceDownSamples = 0
                }

                return
            }

            guard self.isFaceDownArmed else {
                if zAxisVector > threshold {
                    self.stableFaceDownSamples += 1

                    if self.stableFaceDownSamples >= self.requiredStableFaceDownSamples {
                        self.isFaceDownArmed = true
                        self.faceDownArmedAt = Date()
                        self.updateNowPlayingInfo()
                        self.updateLiveActivity()
                    }
                } else {
                    self.stableFaceDownSamples = 0
                }

                return
            }

            if zAxisVector < threshold {
                guard !self.pickupDetected else { return }
                self.handleBreachEvent()
            }
        }

        if motionManager.isAccelerometerAvailable {
            startPickupDetection()
        }
    }

    func stopMonitoring() {
        motionManager.stopDeviceMotionUpdates()
        motionManager.stopAccelerometerUpdates()
        pauseAudioPayload()
        stopBackgroundAudioSession()
        clearModeActivatedNotification()
        endLiveActivity()
        isMonitoring = false
        isFaceDownArmed = false
        stableFaceDownSamples = 0
        faceDownArmedAt = nil
        backgroundedDuringSession = false
        sessionStartedAt = nil
        clearNowPlayingInfo()
    }

    func appDidEnterBackground() {
        guard isMonitoring else { return }
        backgroundedDuringSession = true
    }

    func appDidBecomeActive() {
        guard isMonitoring, isFaceDownArmed, backgroundedDuringSession, !pickupDetected else {
            backgroundedDuringSession = false
            return
        }

        backgroundedDuringSession = false
        handleBreachEvent()
    }

    private func handleBreachEvent() {
        pickupDetected = true
        isFaceDownArmed = false
        stableFaceDownSamples = 0
        faceDownArmedAt = nil
        pickupCountThisSession += 1
        totalPickupCount += 1
        UserDefaults.standard.set(totalPickupCount, forKey: totalPickupCountKey)
        updateNowPlayingInfo()
        updateLiveActivity()
        executeAudioPayload()
    }

    private func resolveBreachByReturningFaceDown() {
        pickupDetected = false
        isFaceDownArmed = true
        stableFaceDownSamples = 0
        faceDownArmedAt = Date()
        pauseAudioPayload()
        updateNowPlayingInfo()
        updateLiveActivity()
    }

    private func startPickupDetection() {
        motionManager.startAccelerometerUpdates(to: .main) { [weak self] data, error in
            guard let self else { return }

            if let error {
                self.report("Accelerometer update failure: \(error.localizedDescription)")
                return
            }

            guard let acceleration = data?.acceleration else { return }
            self.analyzeForPickup(acceleration)
        }
    }

    private func analyzeForPickup(_ acceleration: CMAcceleration) {
        let magnitude = sqrt(
            pow(acceleration.x, 2) +
            pow(acceleration.y, 2) +
            pow(acceleration.z, 2)
        )

        latestAccelerationMagnitude = magnitude

        guard isMonitoring, isFaceDownArmed, !pickupDetected else { return }

        if magnitude < restingAccelerationUpperBound {
            return
        }

        let hasBeenStationaryLongEnough = faceDownArmedAt.map {
            Date().timeIntervalSince($0) >= minimumStationaryDurationBeforeAccelerationPickup
        } ?? false

        if magnitude > accelerometerPickupThreshold && hasBeenStationaryLongEnough {
            handleBreachEvent()
        }
    }

    private func executeAudioPayload() {
        do {
            let targetAudioURL = try alertAudioURLForPlayback()
            try configureAlertAudioSession()
            if alertAudioPlayer == nil || alertAudioURL != targetAudioURL {
                if alertAudioURL != targetAudioURL {
                    alertResumeTime = 0
                }

                alertAudioPlayer = try AVAudioPlayer(contentsOf: targetAudioURL)
                alertAudioURL = targetAudioURL
                alertAudioPlayer?.numberOfLoops = -1
                alertAudioPlayer?.volume = 1.0
            }

            if let alertAudioPlayer {
                alertAudioPlayer.volume = 1.0

                if alertResumeTime > 0, alertResumeTime < alertAudioPlayer.duration {
                    alertAudioPlayer.currentTime = alertResumeTime
                } else if alertResumeTime >= alertAudioPlayer.duration {
                    alertResumeTime = 0
                    alertAudioPlayer.currentTime = 0
                }

                alertAudioPlayer.prepareToPlay()
                alertAudioPlayer.play()
            }

            print("[+] Payload deployed successfully.")
        } catch {
            report("Playback engine failure: \(error.localizedDescription)")
        }
    }

    private func pauseAudioPayload() {
        guard let alertAudioPlayer else { return }

        alertResumeTime = alertAudioPlayer.currentTime
        alertAudioPlayer.pause()
    }

    private func resetAlertAudioPayload() {
        alertAudioPlayer?.stop()
        alertAudioPlayer = nil
        alertAudioURL = nil
        alertResumeTime = 0
    }

    private func configureAlertAudioSession() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default, options: [])
        try audioSession.setActive(true)
    }

    private func alertAudioURLForPlayback() throws -> URL {
        if effectiveSelectedAudioID == Self.customAudioID, let customAudioURL {
            return customAudioURL
        }

        if let bundledAudioURL = bundledDefaultAudioURLs.first(where: {
            bundledAudioID(for: $0) == effectiveSelectedAudioID
        }) {
            return bundledAudioURL
        }

        return try ensureGeneratedDefaultAlarmFile()
    }

    private var effectiveSelectedAudioID: String {
        audioOptions.contains { $0.id == selectedAudioID } ? selectedAudioID : Self.generatedDefaultAudioID
    }

    private var customAudioURL: URL? {
        guard let fileName = UserDefaults.standard.string(forKey: audioUrlKey),
              let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }

        let audioURL = documentsDirectory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: audioURL.path) ? audioURL : nil
    }

    private var bundledDefaultAudioURLs: [URL] {
        guard let audioDirectoryURL = Bundle.main.url(
            forResource: bundledDefaultAudioSubdirectory,
            withExtension: nil
        ) else {
            return []
        }

        let fileManager = FileManager.default
        let audioURLs = (try? fileManager.contentsOfDirectory(
            at: audioDirectoryURL,
            includingPropertiesForKeys: nil
        )) ?? []

        return audioURLs
            .filter { bundledDefaultAudioExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { audioDisplayName(for: $0) < audioDisplayName(for: $1) }
    }

    private func bundledAudioID(for audioURL: URL) -> String {
        "bundled.\(audioURL.lastPathComponent)"
    }

    private func audioDisplayName(for audioURL: URL) -> String {
        audioURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.capitalized }
            .joined(separator: " ")
    }

    private func startBackgroundAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)

            let silentURL = try ensureSilentAudioLoopFile()
            silentAudioPlayer = try AVAudioPlayer(contentsOf: silentURL)
            silentAudioPlayer?.numberOfLoops = -1
            silentAudioPlayer?.prepareToPlay()
            silentAudioPlayer?.play()
            print("[+] Silent background audio loop started.")
        } catch {
            report("Background audio loop failure: \(error.localizedDescription)")
        }
    }

    private func stopBackgroundAudioSession() {
        silentAudioPlayer?.stop()
        silentAudioPlayer = nil
    }

    private func updateNowPlayingInfo() {
        guard isMonitoring else {
            clearNowPlayingInfo()
            return
        }

        let stateLabel: String
        if pickupDetected {
            stateLabel = "Pickup detected"
        } else if isFaceDownArmed {
            stateLabel = "Monitoring active"
        } else {
            stateLabel = "Waiting face-down"
        }

        let elapsedTime = sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Lokin Mode Activated",
            MPMediaItemPropertyArtist: "\(stateLabel) - Pickups this session: \(pickupCountThisSession)",
            MPMediaItemPropertyAlbumTitle: "Total pickups: \(totalPickupCount)",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedTime,
            MPMediaItemPropertyPlaybackDuration: 86_400,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0
        ]
    }

    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    @available(iOS 16.1, *)
    private func liveActivityContentState() -> LokinFocusActivityAttributes.ContentState {
        let startedAt = sessionStartedAt ?? Date()
        let endsAt = startedAt.addingTimeInterval(focusSessionDuration)

        let statusText: String
        if pickupDetected {
            statusText = "Put the phone face-down"
        } else if isFaceDownArmed {
            statusText = "Focus tracking active"
        } else {
            statusText = "Place face-down to arm"
        }

        return LokinFocusActivityAttributes.ContentState(
            sessionStartedAt: startedAt,
            sessionEndsAt: endsAt,
            pickupCountThisSession: pickupCountThisSession,
            totalPickupCount: totalPickupCount,
            statusText: statusText,
            pickupDetected: pickupDetected
        )
    }

    private func startLiveActivity() {
        guard #available(iOS 16.1, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let attributes = LokinFocusActivityAttributes(sessionName: "Deep Focus")
        let state = liveActivityContentState()

        Task {
            await endAllLiveActivities(using: state)

            do {
                if #available(iOS 16.2, *) {
                    let content = ActivityContent(
                        state: state,
                        staleDate: state.sessionEndsAt.addingTimeInterval(60)
                    )
                    _ = try Activity.request(attributes: attributes, content: content, pushType: nil)
                } else {
                    _ = try Activity.request(attributes: attributes, contentState: state, pushType: nil)
                }
            } catch {
                await MainActor.run {
                    report("Live Activity start failure: \(error.localizedDescription)")
                }
            }
        }
    }

    private func updateLiveActivity() {
        guard #available(iOS 16.1, *) else { return }

        let state = liveActivityContentState()
        Task {
            for activity in Activity<LokinFocusActivityAttributes>.activities {
                if #available(iOS 16.2, *) {
                    let content = ActivityContent(
                        state: state,
                        staleDate: state.sessionEndsAt.addingTimeInterval(60)
                    )
                    await activity.update(content)
                } else {
                    await activity.update(using: state)
                }
            }
        }
    }

    private func endLiveActivity() {
        guard #available(iOS 16.1, *) else { return }

        let state = liveActivityContentState()
        Task {
            await endAllLiveActivities(using: state)
        }
    }

    @available(iOS 16.1, *)
    private func endAllLiveActivities(using state: LokinFocusActivityAttributes.ContentState) async {
        for activity in Activity<LokinFocusActivityAttributes>.activities {
            if #available(iOS 16.2, *) {
                let content = ActivityContent(
                    state: state,
                    staleDate: Date()
                )
                await activity.end(content, dismissalPolicy: .immediate)
            } else {
                await activity.end(using: state, dismissalPolicy: .immediate)
            }
        }
    }

    private func observeAudioInterruptions() {
        audioInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleAudioInterruption(notification)
        }
    }

    private func observeAppTermination() {
        appTerminationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopMonitoringForAppTermination()
        }
    }

    private func stopMonitoringForAppTermination() {
        motionManager.stopDeviceMotionUpdates()
        motionManager.stopAccelerometerUpdates()
        pauseAudioPayload()
        stopBackgroundAudioSession()
        clearModeActivatedNotification()
        clearNowPlayingInfo()
        isMonitoring = false
        isFaceDownArmed = false
        pickupDetected = false
        endLiveActivity()
    }

    private func handleAudioInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch type {
        case .began:
            shouldResumeAlertAfterInterruption = pickupDetected && (alertAudioPlayer?.isPlaying == true)
            pauseAudioPayload()
            silentAudioPlayer?.pause()
        case .ended:
            do {
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                report("Audio session resume failure: \(error.localizedDescription)")
            }

            if pickupDetected, shouldResumeAlertAfterInterruption {
                executeAudioPayload()
            } else if isMonitoring {
                startBackgroundAudioSession()
            }

            shouldResumeAlertAfterInterruption = false
        @unknown default:
            break
        }
    }

    private func ensureGeneratedDefaultAlarmFile() throws -> URL {
        let fileManager = FileManager.default
        guard let supportDirectory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw FocusEngineError.missingApplicationSupportDirectory
        }

        try fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let alarmURL = supportDirectory.appendingPathComponent("default_alarm.wav")

        if fileManager.fileExists(atPath: alarmURL.path) {
            return alarmURL
        }

        let sampleRate = 44_100
        let durationSeconds = 3
        let channelCount = 1
        let bitsPerSample = 16
        let bytesPerSample = bitsPerSample / 8
        let sampleCount = sampleRate * durationSeconds
        let dataSize = sampleCount * channelCount * bytesPerSample
        let byteRate = sampleRate * channelCount * bytesPerSample
        let blockAlign = channelCount * bytesPerSample

        var audioData = Data()
        for sampleIndex in 0..<sampleCount {
            let time = Double(sampleIndex) / Double(sampleRate)
            let beatPosition = time.truncatingRemainder(dividingBy: 1.0)
            let isAudibleBeat = beatPosition < 0.42 || (beatPosition >= 0.52 && beatPosition < 0.78)
            let frequency = beatPosition < 0.5 ? 880.0 : 660.0
            let amplitude = isAudibleBeat ? sin(2.0 * Double.pi * frequency * time) * 0.95 : 0
            appendLittleEndian(Int16(amplitude * Double(Int16.max)), to: &audioData)
        }

        var data = Data()
        appendASCII("RIFF", to: &data)
        appendLittleEndian(UInt32(36 + dataSize), to: &data)
        appendASCII("WAVE", to: &data)
        appendASCII("fmt ", to: &data)
        appendLittleEndian(UInt32(16), to: &data)
        appendLittleEndian(UInt16(1), to: &data)
        appendLittleEndian(UInt16(channelCount), to: &data)
        appendLittleEndian(UInt32(sampleRate), to: &data)
        appendLittleEndian(UInt32(byteRate), to: &data)
        appendLittleEndian(UInt16(blockAlign), to: &data)
        appendLittleEndian(UInt16(bitsPerSample), to: &data)
        appendASCII("data", to: &data)
        appendLittleEndian(UInt32(dataSize), to: &data)
        data.append(audioData)

        try data.write(to: alarmURL, options: .atomic)
        return alarmURL
    }

    private func ensureSilentAudioLoopFile() throws -> URL {
        let fileManager = FileManager.default
        guard let supportDirectory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw FocusEngineError.missingApplicationSupportDirectory
        }

        try fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let silentURL = supportDirectory.appendingPathComponent("silent_loop.wav")

        if fileManager.fileExists(atPath: silentURL.path) {
            return silentURL
        }

        let sampleRate = 44_100
        let durationSeconds = 10
        let channelCount = 1
        let bitsPerSample = 16
        let bytesPerSample = bitsPerSample / 8
        let dataSize = sampleRate * durationSeconds * channelCount * bytesPerSample
        let byteRate = sampleRate * channelCount * bytesPerSample
        let blockAlign = channelCount * bytesPerSample

        var data = Data()
        appendASCII("RIFF", to: &data)
        appendLittleEndian(UInt32(36 + dataSize), to: &data)
        appendASCII("WAVE", to: &data)
        appendASCII("fmt ", to: &data)
        appendLittleEndian(UInt32(16), to: &data)
        appendLittleEndian(UInt16(1), to: &data)
        appendLittleEndian(UInt16(channelCount), to: &data)
        appendLittleEndian(UInt32(sampleRate), to: &data)
        appendLittleEndian(UInt32(byteRate), to: &data)
        appendLittleEndian(UInt16(blockAlign), to: &data)
        appendLittleEndian(UInt16(bitsPerSample), to: &data)
        appendASCII("data", to: &data)
        appendLittleEndian(UInt32(dataSize), to: &data)
        data.append(Data(repeating: 0, count: dataSize))

        try data.write(to: silentURL, options: .atomic)
        return silentURL
    }

    private func appendASCII(_ value: String, to data: inout Data) {
        if let ascii = value.data(using: .ascii) {
            data.append(ascii)
        }
    }

    private func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndianValue = value.littleEndian
        withUnsafeBytes(of: &littleEndianValue) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    private func requestNotificationPermission(completion: (() -> Void)? = nil) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                completion?()
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                    if let error {
                        print("[-] Notification authorization failure: \(error.localizedDescription)")
                    } else {
                        print("[+] Notification authorization granted: \(granted)")
                    }

                    if granted {
                        completion?()
                    }
                }
            case .denied:
                print("[-] Notifications are disabled. Lock Screen status cannot be shown.")
            @unknown default:
                break
            }
        }
    }

    private func sendModeActivatedNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Lokin mode activated"
        content.body = "Focus tracking is active. Keep the phone face-down."
        content.sound = nil

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(
            identifier: "lokin-mode-active",
            content: content,
            trigger: trigger
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                print("[-] Mode notification delivery failure: \(error.localizedDescription)")
            }
        }
    }

    private func clearModeActivatedNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["lokin-mode-active"])
        center.removeDeliveredNotifications(withIdentifiers: ["lokin-mode-active"])
    }

    private func report(_ message: String) {
        lastErrorMessage = message
        print("[-] \(message)")
    }
}

private enum FocusEngineError: LocalizedError {
    case missingApplicationSupportDirectory

    var errorDescription: String? {
        switch self {
        case .missingApplicationSupportDirectory:
            return "Unable to locate the app support container."
        }
    }
}

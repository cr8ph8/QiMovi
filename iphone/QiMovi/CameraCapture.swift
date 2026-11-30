import Foundation
import CoreMotion
import Combine
import UIKit
import ARKit
import AVFoundation
import simd

struct PhoneMotionSample: Codable, Sendable {
    let timeSeconds: Double
    let quaternionXYZW: [Double]
    var positionMeters: [Double]? = nil
}

struct RotationClapperMark: Codable, Sendable {
    let clapperId: String
    let timeSeconds: Double
    let takeNumber: Int
}

struct PhoneMotionTake: Codable, Identifiable, Sendable {
    let schemaVersion: String
    let id: String
    let projectId: String
    let projectTitle: String?
    let sourceHash: String?
    let sceneId: String?
    let shotId: String
    let shotTitle: String?
    let recordedAt: Date
    let durationSeconds: Double
    let requestedSampleRateHz: Int
    let measurement: String
    let referenceFrame: String
    let deviceAxes: String
    let relativeAttitudeMethod: String
    let quaternionOrder: String
    let screenOrientationAtStart: String
    let referenceQuaternionXYZW: [Double]
    let stopReason: String
    let classification: String
    let desktopPlaybackReady: Bool
    let samples: [PhoneMotionSample]
    var shotSourceHash: String? = nil
    var clapperMarks: [RotationClapperMark]? = nil
}

struct SavedPhoneMotionTake: Identifiable {
    let take: PhoneMotionTake
    let url: URL
    var id: String { take.id }
}

enum PhoneRotationMath {
    static func normalized(_ values: [Double], following previous: [Double]? = nil) -> [Double]? {
        guard values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
        let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0.000_001 else { return nil }
        let normalized = values.map { $0 / norm }
        guard let previous, previous.count == 4 else { return normalized }
        let dot = zip(previous, normalized).reduce(0) { $0 + $1.0 * $1.1 }
        return dot < 0 ? normalized.map { -$0 } : normalized
    }
}

@MainActor
final class CameraCapture: ObservableObject {
    // Retain a failed-to-save take across tab/project view replacement until the user retries.
    static let shared = CameraCapture()
    static let maximumDuration: TimeInterval = 180
    static let maximumSamples = 5_401
    static let sampleRate = 30
    static let spatialDuration: TimeInterval = 12
    static let spatialSampleLimit = 361
    static let spatialSchema = "qimovi-phone-spatial/v1"

    enum Mode: String, CaseIterable, Identifiable {
        case spatial = "Spatial"
        case rotation = "Rotation"
        var id: Self { self }
    }

    @Published private(set) var mode: Mode = ARWorldTrackingConfiguration.isSupported ? .spatial : .rotation
    @Published private(set) var isMonitoring = false
    @Published private(set) var isRecording = false
    @Published private(set) var hasReading = false
    @Published private(set) var yaw = 0.0
    @Published private(set) var pitch = 0.0
    @Published private(set) var roll = 0.0
    @Published private(set) var elapsed = 0.0
    @Published private(set) var sampleCount = 0
    @Published private(set) var message: String?
    @Published private(set) var savedTakes: [SavedPhoneMotionTake] = []
    @Published private(set) var hasUnsavedTake = false

    private let motion = CMMotionManager()
    private var session: ARSession?
    private var permissionTask: Task<Void, Never>?
    private var inverseSpatialStart: simd_float4x4?
    private var spatialOrientation: UIInterfaceOrientation = .portrait
    private var pollTask: Task<Void, Never>?
    private var reference: CMAttitude?
    private var originTimestamp: TimeInterval?
    private var lastTimestamp: TimeInterval?
    private var samples: [PhoneMotionSample] = []
    private var clapperMarks: [RotationClapperMark] = []
    private var context: RecordingContext?
    private var unsavedTake: PhoneMotionTake?
    private var monitorBeganAt = Date()
    private let directory: URL

    private struct RecordingContext {
        let id: String
        let projectId: String
        let projectTitle: String?
        let sourceHash: String?
        let sceneId: String?
        let shotId: String
        let shotTitle: String?
        let shotSourceHash: String?
        let recordedAt: Date
        let orientation: String
        let referenceQuaternion: [Double]
    }

    init() {
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QiMoviAlpha/Production/Camera", isDirectory: true)
        reloadTakes()
    }

    var isAvailable: Bool { motion.isDeviceMotionAvailable }

    func selectMode(_ next: Mode) {
        guard !isRecording, mode != next else { return }
        pause()
        mode = next
        message = nil
    }

    func enableMotion() {
        guard !isMonitoring else { return }
        if mode == .spatial {
            enableSpatial()
            return
        }
        guard motion.isDeviceMotionAvailable,
              CMMotionManager.availableAttitudeReferenceFrames().contains(.xArbitraryZVertical) else {
            message = "Motion capture needs a supported iPhone. The Simulator cannot record a movement."
            return
        }
        message = nil
        reference = nil
        hasReading = false
        lastTimestamp = nil
        monitorBeganAt = Date()
        motion.deviceMotionUpdateInterval = 1.0 / Double(Self.sampleRate)
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        isMonitoring = true
        startPolling()
    }

    private func enableSpatial() {
        guard ARWorldTrackingConfiguration.isSupported else {
            message = "Spatial capture requires an ARKit-capable iPhone. Rotation capture is also available on supported devices."
            return
        }
        guard permissionTask == nil else { return }
        permissionTask = Task { [weak self] in
            let authorized = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, !Task.isCancelled else { return }
            self.permissionTask = nil
            guard authorized else {
                self.message = "Allow Camera access in Settings to track position."
                return
            }
            let configuration = ARWorldTrackingConfiguration()
            configuration.worldAlignment = .gravity
            let session = ARSession()
            self.session = session
            self.message = nil
            self.hasReading = false
            self.lastTimestamp = nil
            self.monitorBeganAt = Date()
            session.run(configuration)
            self.isMonitoring = true
            self.startPolling()
        }
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isMonitoring else { return }
                if self.mode == .spatial { self.readSpatial() }
                else { self.readMotion() }
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            }
        }
    }

    func recenter() {
        guard mode == .rotation, !isRecording, let reading = motion.deviceMotion else { return }
        reference = reading.attitude.copy() as? CMAttitude
        yaw = 0; pitch = 0; roll = 0
        message = "Starting orientation reset. Each recording also starts from zero."
    }

    func start(projectID: String?, projectTitle: String?, sourceHash: String?,
               sceneID: String?, shotID: String?, shotTitle: String?, shotSourceHash: String? = nil) {
        guard !isRecording, !hasUnsavedTake else { return }
        guard let projectID, !projectID.isEmpty, let shotID, !shotID.isEmpty else {
            message = "Select a project and shot before recording a movement."
            return
        }
        if mode == .spatial {
            guard sceneID?.isEmpty == false, sourceHash != nil, shotSourceHash != nil else {
                message = "Import the current desktop shot package before recording a spatial take."
                return
            }
            guard isMonitoring, hasReading, let frame = session?.currentFrame,
                  case .normal = frame.camera.trackingState,
                  ProcessInfo.processInfo.systemUptime - frame.timestamp < 0.5 else {
                message = "Wait for stable spatial tracking before recording."
                return
            }
            let orientation = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }?.interfaceOrientation ?? .portrait
            spatialOrientation = orientation
            let view = frame.camera.viewMatrix(for: orientation)
            inverseSpatialStart = view
            begin(projectID: projectID, projectTitle: projectTitle, sourceHash: sourceHash,
                sceneID: sceneID, shotID: shotID, shotTitle: shotTitle, shotSourceHash: shotSourceHash,
                time: frame.timestamp, orientation: String(describing: orientation),
                referenceQuaternion: [0, 0, 0, 1], position: [0, 0, 0])
            return
        }
        guard isMonitoring, hasReading, let reading = motion.deviceMotion,
              let referenceCopy = reading.attitude.copy() as? CMAttitude,
              ProcessInfo.processInfo.systemUptime - reading.timestamp < 0.5 else {
            message = "Enable motion and wait for a current reading."
            return
        }
        reference = referenceCopy
        begin(projectID: projectID, projectTitle: projectTitle, sourceHash: sourceHash,
            sceneID: sceneID, shotID: shotID, shotTitle: shotTitle, shotSourceHash: shotSourceHash,
            time: reading.timestamp, orientation: Self.orientationName, referenceQuaternion: Self.components(referenceCopy.quaternion))
    }

    private func begin(projectID: String, projectTitle: String?, sourceHash: String?,
                       sceneID: String?, shotID: String, shotTitle: String?, shotSourceHash: String?,
                       time: TimeInterval, orientation: String, referenceQuaternion: [Double], position: [Double]? = nil) {
        originTimestamp = time
        lastTimestamp = time
        samples = [PhoneMotionSample(timeSeconds: 0, quaternionXYZW: [0, 0, 0, 1], positionMeters: position)]
        clapperMarks = []
        context = RecordingContext(id: UUID().uuidString.lowercased(), projectId: projectID,
            projectTitle: projectTitle, sourceHash: sourceHash, sceneId: sceneID, shotId: shotID,
            shotTitle: shotTitle, shotSourceHash: shotSourceHash, recordedAt: Date(), orientation: orientation,
            referenceQuaternion: referenceQuaternion)
        elapsed = 0; sampleCount = 1
        message = nil
        isRecording = true
    }

    func clapperContext(projectID: String, sourceHash: String?, sceneID: String, shotID: String) -> (id: String, seconds: Double)? {
        guard isRecording, let context, context.projectId == projectID, context.sourceHash == sourceHash,
              context.sceneId == sceneID, context.shotId == shotID, samples.count >= 2 else { return nil }
        return (context.id, elapsed)
    }

    func addClapperMark(_ mark: ClapperMark) {
        guard isRecording, let context, mark.recordingId == context.id,
              let seconds = mark.recordingTimeSeconds, seconds >= 0, seconds <= elapsed,
              clapperMarks.count < 100, !clapperMarks.contains(where: { $0.clapperId == mark.id }) else { return }
        clapperMarks.append(RotationClapperMark(clapperId: mark.id, timeSeconds: seconds, takeNumber: mark.takeNumber))
    }

    func stop(reason: String = "USER_STOPPED") {
        guard isRecording else { return }
        isRecording = false
        guard let context, samples.count >= 2 else {
            samples = []; self.context = nil
            message = "No movement saved. Record at least two sensor samples."
            return
        }
        let spatial = mode == .spatial
        let take = PhoneMotionTake(schemaVersion: spatial ? Self.spatialSchema : "qimovi-phone-rotation/v1", id: context.id,
            projectId: context.projectId, projectTitle: context.projectTitle, sourceHash: context.sourceHash,
            sceneId: context.sceneId, shotId: context.shotId, shotTitle: context.shotTitle,
            recordedAt: context.recordedAt, durationSeconds: samples.last!.timeSeconds,
            requestedSampleRateHz: Self.sampleRate, measurement: spatial ? "ARKIT_POSITION_AND_ORIENTATION" : "DEVICE_ORIENTATION_ONLY",
            referenceFrame: spatial ? "START_CAMERA_LOCAL_METERS" : "CORE_MOTION_X_ARBITRARY_Z_VERTICAL",
            deviceAxes: spatial ? "RIGHT_HANDED_X_RIGHT_Y_UP_NEGATIVE_Z_FORWARD" : "RIGHT_HANDED_X_RIGHT_Y_TOP_Z_OUT_OF_DISPLAY_PORTRAIT",
            relativeAttitudeMethod: spatial ? "inverse(startCameraToWorld) * cameraToWorld" : "CMAttitude.multiply(byInverseOf: startAttitude)", quaternionOrder: "XYZW",
            screenOrientationAtStart: context.orientation, referenceQuaternionXYZW: context.referenceQuaternion,
            stopReason: reason, classification: spatial ? "SPATIAL_REHEARSAL_PENDING_REVIEW" : "ROTATION_REHEARSAL_PENDING_REVIEW",
            desktopPlaybackReady: false, samples: samples, shotSourceHash: context.shotSourceHash, clapperMarks: clapperMarks)
        unsavedTake = take
        hasUnsavedTake = true
        self.context = nil
        samples = []
        savePendingTake()
    }

    func pause() {
        stop(reason: "CAPTURE_VIEW_OR_APP_LEFT_FOREGROUND")
        permissionTask?.cancel(); permissionTask = nil
        pollTask?.cancel(); pollTask = nil
        motion.stopDeviceMotionUpdates()
        session?.pause(); session = nil
        inverseSpatialStart = nil
        isMonitoring = false; hasReading = false
        reference = nil
    }

    func savePendingTake() {
        guard let take = unsavedTake else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let bytes = try encoder.encode(take)
            let prefix = take.schemaVersion == Self.spatialSchema ? "spatial" : "rotation"
            let url = directory.appendingPathComponent("\(prefix)-\(take.id).json")
            try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            unsavedTake = nil; hasUnsavedTake = false
            message = "Movement saved on this iPhone."
            reloadTakes()
        } catch {
            message = "The movement is still held here, but could not be saved. Keep this screen open and retry. \(error.localizedDescription)"
        }
    }

    private func readMotion() {
        guard let reading = motion.deviceMotion else {
            if Date().timeIntervalSince(monitorBeganAt) > 5 {
                pause()
                message = "No motion reading arrived. Check Motion & Fitness access in Settings, then try again."
            }
            return
        }
        guard ProcessInfo.processInfo.systemUptime - reading.timestamp < 0.5 else {
            pause()
            if !hasUnsavedTake { message = "Motion readings stopped. Review saved movements below, then enable motion to try again." }
            return
        }
        guard reading.timestamp != lastTimestamp else { return }
        if isRecording, let lastTimestamp, reading.timestamp - lastTimestamp > 0.5 {
            stop(reason: "SENSOR_GAP")
            if !hasUnsavedTake { message = "Recording stopped at a sensor gap. Review the saved movement below." }
        }
        lastTimestamp = reading.timestamp
        hasReading = true
        if reference == nil { reference = reading.attitude.copy() as? CMAttitude }
        guard let reference, let relative = reading.attitude.copy() as? CMAttitude else { return }
        relative.multiply(byInverseOf: reference)
        guard let components = PhoneRotationMath.normalized(Self.components(relative.quaternion), following: samples.last?.quaternionXYZW),
              [relative.yaw, relative.pitch, relative.roll].allSatisfy(\.isFinite) else {
            pause(); message = "The sensor returned an invalid reading. Enable motion to try again."
            return
        }
        yaw = relative.yaw * 180 / .pi
        pitch = relative.pitch * 180 / .pi
        roll = relative.roll * 180 / .pi
        guard isRecording, let originTimestamp else { return }
        let time = reading.timestamp - originTimestamp
        guard time > (samples.last?.timeSeconds ?? -1) else { return }
        if time > Self.maximumDuration || samples.count >= Self.maximumSamples {
            stop(reason: "THREE_MINUTE_LIMIT")
            return
        }
        samples.append(PhoneMotionSample(timeSeconds: time, quaternionXYZW: components))
        elapsed = time; sampleCount = samples.count
    }

    private func readSpatial() {
        guard let frame = session?.currentFrame,
              ProcessInfo.processInfo.systemUptime - frame.timestamp < 0.5 else {
            hasReading = false
            if isRecording { endSpatial("TRACKING_LOST", message: "Tracking stopped.") }
            else if Date().timeIntervalSince(monitorBeganAt) > 5 {
                pause()
                if !hasUnsavedTake { message = "No camera frames arrived. Enable spatial tracking again." }
            }
            return
        }
        guard case .normal = frame.camera.trackingState else {
            hasReading = false
            if isRecording { endSpatial("TRACKING_LOST", message: "Tracking stopped.") }
            return
        }
        if !hasReading { hasReading = true }
        guard isRecording, let originTimestamp, let inverseSpatialStart, let previous = samples.last else { return }
        let time = frame.timestamp - originTimestamp
        let gap = time - previous.timeSeconds
        guard gap >= 0.025 else { return }
        guard gap <= 0.5 else { endSpatial("SENSOR_GAP", message: "A tracking gap ended the take."); return }
        guard time <= Self.spatialDuration, samples.count < Self.spatialSampleLimit else {
            stop(reason: "TWELVE_SECOND_LIMIT"); return
        }
        let transform = inverseSpatialStart * frame.camera.viewMatrix(for: spatialOrientation).inverse
        let translation = transform.columns.3
        let position = [Double(translation.x), Double(translation.y), Double(translation.z)]
        let q = simd_quatf(transform).vector
        guard position.allSatisfy({ $0.isFinite && abs($0) <= 25 }),
              let quaternion = PhoneRotationMath.normalized([Double(q.x), Double(q.y), Double(q.z), Double(q.w)], following: previous.quaternionXYZW)
        else { endSpatial("POSE_OUT_OF_RANGE", message: "The camera pose exceeded the rehearsal bounds."); return }
        samples.append(PhoneMotionSample(timeSeconds: time, quaternionXYZW: quaternion, positionMeters: position))
        elapsed = time; sampleCount = samples.count
    }

    private func endSpatial(_ reason: String, message status: String) {
        let enoughSamples = samples.count >= 2
        stop(reason: reason)
        if !hasUnsavedTake { message = enoughSamples ? "\(status) Review the saved portion below." : "\(status) Record again after tracking recovers." }
    }

    private func reloadTakes() {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            savedTakes = urls.compactMap { url in
                guard (url.lastPathComponent.hasPrefix("rotation-") || url.lastPathComponent.hasPrefix("spatial-")), url.pathExtension == "json",
                      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true, let size = values.fileSize, size > 0, size < 4 * 1024 * 1024,
                      let data = try? Data(contentsOf: url),
                      let take = try? decoder.decode(PhoneMotionTake.self, from: data),
                      [Self.spatialSchema, "qimovi-phone-rotation/v1"].contains(take.schemaVersion), take.samples.count <= Self.maximumSamples,
                      take.durationSeconds.isFinite, take.durationSeconds >= 0, take.durationSeconds <= Self.maximumDuration
                else { return nil }
                return SavedPhoneMotionTake(take: take, url: url)
            }.sorted { $0.take.recordedAt > $1.take.recordedAt }
        } catch { message = "Saved movements could not be read: \(error.localizedDescription)" }
    }

    private static func components(_ q: CMQuaternion) -> [Double] { [q.x, q.y, q.z, q.w] }

    private static var orientationName: String {
        switch UIDevice.current.orientation {
        case .portrait: "PORTRAIT"
        case .portraitUpsideDown: "PORTRAIT_UPSIDE_DOWN"
        case .landscapeLeft: "LANDSCAPE_LEFT"
        case .landscapeRight: "LANDSCAPE_RIGHT"
        case .faceUp: "FACE_UP"
        case .faceDown: "FACE_DOWN"
        default: "UNKNOWN"
        }
    }
}

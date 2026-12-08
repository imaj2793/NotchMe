import AppKit
import Combine
import CoreAudio
import Foundation

/// Captures only the selected music player's output, then publishes a small
/// frequency-level snapshot for the notch visualizer.
@MainActor
final class AudioTapMonitor: ObservableObject {
    private static let bandCount = 13
    private static let fftWindowSize = 2048

    @Published private(set) var levels = Array(repeating: 0.0, count: bandCount)
    @Published private(set) var isCapturing = false

    private let sampleRing = AudioSampleRing(capacity: fftWindowSize)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var processTapID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var refreshTimer: Timer?
    private var sampleRate = 48_000.0
    private var activeBundleID: String?
    private var smoothedLevels = Array(repeating: 0.0, count: bandCount)
    private var nextStartAttemptAt = Date.distantPast

    func start(bundleID: String) {
        guard #available(macOS 14.2, *) else { return }
        if activeBundleID == bundleID, aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) { return }
        let changingPlayer = activeBundleID != nil && activeBundleID != bundleID
        guard changingPlayer || Date.now >= nextStartAttemptAt else { return }
        nextStartAttemptAt = Date.now.addingTimeInterval(3)
        stop()

        let processIDs = Self.audioProcessIDs(bundleID: bundleID)
        guard !processIDs.isEmpty else { return }

        let tapDescription = CATapDescription(monoMixdownOfProcesses: processIDs)
        tapDescription.name = "NotchMe Music Visualizer"
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .unmuted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(tapDescription, &tapID) == noErr,
              tapID != AudioObjectID(kAudioObjectUnknown) else { return }
        processTapID = tapID

        var tapFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &formatSize, &tapFormat) == noErr,
           tapFormat.mSampleRate > 0 {
            sampleRate = tapFormat.mSampleRate
        }

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "NotchMe Music Visualizer",
            kAudioAggregateDeviceUIDKey as String: "dev.notchme.visualizer.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [[
                kAudioSubTapUIDKey as String: tapDescription.uuid.uuidString,
                kAudioSubTapDriftCompensationKey as String: true
            ]]
        ]

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID) == noErr,
              aggregateID != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(tapID)
            processTapID = AudioObjectID(kAudioObjectUnknown)
            return
        }
        aggregateDeviceID = aggregateID

        let ring = sampleRing
        var createdIOProc: AudioDeviceIOProcID?
        let ioBlock = Self.makeAudioIOBlock(ring: ring)
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProc, aggregateID, nil, ioBlock)
        guard ioStatus == noErr, let createdIOProc else {
            stop()
            return
        }
        ioProcID = createdIOProc
        guard AudioDeviceStart(aggregateID, createdIOProc) == noErr else {
            stop()
            return
        }

        activeBundleID = bundleID
        isCapturing = true
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateLevels() }
        }
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard #available(macOS 14.2, *) else { return }
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if processTapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(processTapID)
        }
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        processTapID = AudioObjectID(kAudioObjectUnknown)
        ioProcID = nil
        activeBundleID = nil
        isCapturing = false
        sampleRing.clear()
        smoothedLevels = Array(repeating: 0.0, count: Self.bandCount)
        levels = smoothedLevels
    }

    nonisolated private static func makeAudioIOBlock(ring: AudioSampleRing) -> AudioDeviceIOBlock {
        { _, inputData, _, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            for buffer in buffers {
                guard let rawData = buffer.mData else { continue }
                let floatCount = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                guard floatCount > 0 else { continue }
                ring.append(UnsafeBufferPointer(start: rawData.assumingMemoryBound(to: Float.self), count: floatCount))
            }
        }
    }

    private func updateLevels() {
        guard isCapturing else { return }
        let samples = sampleRing.snapshot()
        guard samples.count == Self.fftWindowSize else { return }
        let nyquist = sampleRate / 2
        let frequencies = (0..<Self.bandCount).map { index in
            min(nyquist * 0.88, 60 * pow(1.48, Double(index)))
        }
        let windowSize = Double(samples.count)
        let normalized = frequencies.map { frequency -> Double in
            let omega = 2 * Double.pi * frequency / sampleRate
            let coefficient = 2 * cos(omega)
            var previous = 0.0
            var previousPrevious = 0.0
            for (index, sample) in samples.enumerated() {
                let hann = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / (windowSize - 1))
                let current = Double(sample) * hann + coefficient * previous - previousPrevious
                previousPrevious = previous
                previous = current
            }
            let power = max(0, previous * previous + previousPrevious * previousPrevious - coefficient * previous * previousPrevious)
            let magnitude = sqrt(power) / windowSize
            return min(1, pow(magnitude * 26, 0.72))
        }

        smoothedLevels = zip(smoothedLevels, normalized).map { old, new in
            new > old ? old * 0.35 + new * 0.65 : old * 0.78 + new * 0.22
        }
        levels = smoothedLevels
    }

    private static func audioProcessIDs(bundleID: String) -> [AudioObjectID] {
        let runningPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        guard !runningPIDs.isEmpty else { return [] }

        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var listSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddress, 0, nil, &listSize) == noErr else { return [] }
        let count = Int(listSize) / MemoryLayout<AudioObjectID>.size
        var processObjects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddress, 0, nil, &listSize, &processObjects) == noErr else { return [] }

        return processObjects.filter { processObject in
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var processPID: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            let status = AudioObjectGetPropertyData(processObject, &pidAddress, 0, nil, &pidSize, &processPID)
            return status == noErr && runningPIDs.contains(processPID)
        }
    }
}

private final class AudioSampleRing: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float]
    private var nextIndex = 0
    private var writtenCount = 0

    init(capacity: Int) {
        samples = Array(repeating: 0, count: capacity)
    }

    func append(_ incoming: UnsafeBufferPointer<Float>) {
        lock.lock()
        for sample in incoming {
            samples[nextIndex] = sample.isFinite ? sample : 0
            nextIndex = (nextIndex + 1) % samples.count
            writtenCount = min(samples.count, writtenCount + 1)
        }
        lock.unlock()
    }

    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard writtenCount == samples.count else { return [] }
        return (0..<samples.count).map { samples[(nextIndex + $0) % samples.count] }
    }

    func clear() {
        lock.lock()
        samples = Array(repeating: 0, count: samples.count)
        nextIndex = 0
        writtenCount = 0
        lock.unlock()
    }
}

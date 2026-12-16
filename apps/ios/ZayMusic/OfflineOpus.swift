import AVFoundation
import Foundation

/// AVQueuePlayer still owns playback, background audio, seeking and transitions.
/// Its resource loader holds a weak delegate, so each item owns its own decoder.
final class OfflineOpusItem: AVPlayerItem, @unchecked Sendable {
    private let loader: OpusResourceLoader
    var file: URL { loader.file }

    /// Ask AVFoundation to open the same virtual WAVE the queue uses before
    /// scheduling replacements on this device. No playback or session activation.
    static func checkPlayback() async -> Bool {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try OpusPlaybackProbe.sample.write(to: file, options: .withoutOverwriting)
            let item = OfflineOpusItem(file: file)
            let asset = item.asset
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                asset.cancelLoading()
            }
            defer { timeout.cancel(); withExtendedLifetime(item) {} }
            let (playable, duration) = try await asset.load(.isPlayable, .duration)
            return OpusPlaybackProbe.accepts(playable: playable, duration: duration.seconds)
        } catch { return false }
    }

    init(file: URL) {
        let loader = OpusResourceLoader(file: file)
        self.loader = loader
        // Give repeated plays independent request lifetimes and seek positions.
        let url = URL(string: "zay-opus://local/\(UUID().uuidString).wav")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        super.init(asset: asset, automaticallyLoadedAssetKeys: nil)
    }
}

/// All access to the file and libopus runs on this item's serial queue. A long
/// read yields between blocks so that a seek or cancellation can take over.
private final class OpusResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let file: URL
    let queue = DispatchQueue(label: "io.zaymusic.opus", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var source: OpusAudio?

    init(file: URL) { self.file = file }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        queue.async { [weak self] in self?.serve(request) }
        return true
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) {
        guard !request.isCancelled, !request.isFinished else { return }
        do {
            let audio = try source ?? OpusAudio(path: file.path)
            source = audio
            guard !request.isCancelled, !request.isFinished else { return }
            let size = audio.contentLength()
            if let info = request.contentInformationRequest {
                info.contentType = AVFileType.wav.rawValue
                info.contentLength = Int64(size)
                info.isByteRangeAccessSupported = true
                info.isEntireLengthAvailableOnDemand = true
            }
            if let data = request.dataRequest {
                guard let range = OpusReadRange(fileSize: size, requested: data.requestedOffset,
                                                current: data.currentOffset, length: data.requestedLength,
                                                toEnd: data.requestsAllDataToEndOfResource) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if range.count > 0 {
                    let bytes = try audio.read(offset: range.offset, length: range.count)
                    guard !request.isCancelled, !request.isFinished else { return }
                    guard bytes.count == range.count else { throw CocoaError(.fileReadCorruptFile) }
                    data.respond(with: bytes)
                }
                if !range.finishesRequest {
                    queue.async { [weak self] in self?.serve(request) }
                    return
                }
            }
            request.finishLoading()
        } catch {
            if !request.isCancelled, !request.isFinished { request.finishLoading(with: error) }
        }
    }
}

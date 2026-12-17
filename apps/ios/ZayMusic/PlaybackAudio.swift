import AudioToolbox
import Foundation

/// Decode a short suffix away from the player. No analysis seeks the live
/// decoder, changes a download, or waits on the audio render thread.
enum PlaybackAudio {
    static func endTime(url: URL, duration: Double) async -> Double? {
        guard !Task.isCancelled, duration.isFinite, duration > 1 else { return nil }
        if url.isFileURL {
            if url.pathExtension == "zopus" {
                guard let opus = try? OpusAudio(path: url.path) else { return nil }
                let file = AudioBytes(size: Int64(opus.contentLength())) { offset, count in
                    guard offset >= 0, count <= 128 * 1024 else { return nil }
                    return try? opus.read(offset: UInt64(offset), length: UInt32(count))
                }
                return file.endTime(duration: duration)
            }
            var file: ExtAudioFileRef?
            guard ExtAudioFileOpenURL(url as CFURL, &file) == noErr, let file else { return nil }
            defer { ExtAudioFileDispose(file) }
            return decode(file, duration: duration)
        }
        guard let ranges = try? await loadRanges(url: url, duration: duration), !Task.isCancelled else { return nil }
        return endTime(ranges: ranges, duration: duration)
    }

    static func endTime(ranges: PlaybackRanges, duration: Double) -> Double? {
        AudioBytes(size: ranges.size, read: ranges.bytes).endTime(duration: duration)
    }

    /// Core Audio needs the file's index and the packets at its end. Any
    /// request for a byte outside those ranges fails the optional analysis.
    private static func loadRanges(url: URL, duration: Double) async throws -> PlaybackRanges? {
        guard ["https", "http"].contains(url.scheme), url.pathExtension != "m3u8" else { return nil }
        func read(_ start: Int64, _ count: Int, validator: String? = nil) async throws -> (Data, Int64, String?)? {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.setValue("bytes=\(start)-\(start + Int64(count - 1))", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
            let (stream, response) = try await URLSession.shared.bytes(for: request)
            defer { stream.task.cancel() }
            // Reject an ignored range before downloading the entire recording.
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  let size = PlaybackRanges.fileSize(contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                                                     offset: start, count: count) else { return nil }
            var bytes = Data()
            bytes.reserveCapacity(count)
            for try await byte in stream {
                guard bytes.count < count, !Task.isCancelled else { return nil }
                bytes.append(byte)
            }
            guard bytes.count == min(Int64(count), size - start) else { return nil }
            let tag = http.value(forHTTPHeaderField: "ETag")
            guard validator == nil || tag == validator else { return nil }
            return (bytes, size, tag?.hasPrefix("W/") == true ? nil : tag)
        }
        guard let (prefix, size, tag) = try await read(0, PlaybackRanges.prefixSize) else { return nil }
        if size == prefix.count { return PlaybackRanges(size: size, prefix: prefix, suffix: Data()) }
        let length = PlaybackRanges.suffixSize(fileSize: size, duration: duration)
        guard length > 0, !Task.isCancelled,
              let (suffix, total, _) = try await read(size - Int64(length), length, validator: tag),
              size == total else { return nil }
        return PlaybackRanges(size: size, prefix: prefix, suffix: suffix)
    }

    private final class AudioBytes {
        let size: Int64
        let read: (Int64, Int) -> Data?

        init(size: Int64, read: @escaping (Int64, Int) -> Data?) {
            self.size = size
            self.read = read
        }

        func endTime(duration: Double) -> Double? {
            var file: AudioFileID?
            // The callbacks are synchronous. Keep the source alive until both
            // the decoder and its borrowed file handle have closed.
            defer { withExtendedLifetime(self) {} }
            let result = AudioFileOpenWithCallbacks(Unmanaged.passUnretained(self).toOpaque(), { context, offset, count, buffer, actual in
                actual.pointee = 0
                let source = Unmanaged<AudioBytes>.fromOpaque(context).takeUnretainedValue()
                guard !Task.isCancelled, let bytes = source.read(offset, Int(count)),
                      bytes.count <= count else { return kAudioFileInvalidChunkError }
                bytes.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: bytes.count)
                actual.pointee = UInt32(bytes.count)
                return noErr
            }, nil, { context in
                Unmanaged<AudioBytes>.fromOpaque(context).takeUnretainedValue().size
            }, nil, 0, &file)
            guard result == noErr, let file else { return nil }
            defer { AudioFileClose(file) }
            var decoder: ExtAudioFileRef?
            guard ExtAudioFileWrapAudioFileID(file, false, &decoder) == noErr, let decoder else { return nil }
            defer { ExtAudioFileDispose(decoder) }
            return PlaybackAudio.decode(decoder, duration: duration)
        }
    }

    private static func decode(_ file: ExtAudioFileRef, duration: Double) -> Double? {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        var frames: Int64 = 0
        var lengthSize = UInt32(MemoryLayout.size(ofValue: frames))
        guard ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &format) == noErr,
              ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &frames) == noErr,
              var tail = PlaybackTail(totalFrames: frames, rate: format.mSampleRate,
                                      channels: Int(format.mChannelsPerFrame)) else { return nil }
        let stride = format.mChannelsPerFrame * 4
        var output = AudioStreamBasicDescription(mSampleRate: format.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: stride, mFramesPerPacket: 1,
            mBytesPerFrame: stride, mChannelsPerFrame: format.mChannelsPerFrame, mBitsPerChannel: 32, mReserved: 0)
        guard ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, size, &output) == noErr,
              ExtAudioFileSeek(file, tail.startFrame) == noErr else { return nil }
        var samples = [Float](repeating: 0, count: 8192 * tail.channels)
        return samples.withUnsafeMutableBufferPointer { buffer in
            while tail.remaining > 0 {
                var count = UInt32(min(8192, tail.remaining))
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: format.mChannelsPerFrame, mDataByteSize: count * stride, mData: buffer.baseAddress))
                guard !Task.isCancelled, ExtAudioFileRead(file, &count, &list) == noErr,
                      count <= 8192, list.mBuffers.mDataByteSize >= count * stride else { return nil }
                let decoded = UnsafeBufferPointer(start: buffer.baseAddress, count: Int(count) * tail.channels)
                guard tail.append(decoded) else { return nil }
            }
            return tail.endTime(itemDuration: duration)
        }
    }
}

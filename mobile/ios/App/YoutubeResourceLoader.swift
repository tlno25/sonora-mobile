import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Feed the same AVPlayer used by local/server tracks from the upstream
/// authenticated byte source. Keep the delegate alive for the asset's lifetime.
final class YoutubeResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let account: ServiceAccount
    private let link: ServiceLink
    private var audio: YoutubeAudio?
    private let queue = DispatchQueue(label: "sonora.youtube.resource", qos: .userInitiated)

    init(account: ServiceAccount, link: ServiceLink) {
        self.account = account
        self.link = link
    }

    func item(url: URL) -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return AVPlayerItem(asset: asset)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        do {
            if request.isCancelled { return false }
            if audio == nil {
                audio = try account.openYoutubeAudio(id: link.id, directory: FileManager.default.temporaryDirectory.path)
            }
            guard let audio else { throw URLError(.cannotDecodeContentData) }
            let total = Int64(audio.totalBytes())
            if let info = request.contentInformationRequest {
                info.contentType = UTType.mpeg4Audio.identifier
                info.contentLength = total
                info.isByteRangeAccessSupported = true
            }
            guard let data = request.dataRequest else {
                request.finishLoading()
                return true
            }
            let start = data.requestedOffset
            guard start >= 0, start <= total else { throw URLError(.cannotDecodeContentData) }
            let end = data.requestsAllDataToEndOfResource
                ? total : start + min(Int64(data.requestedLength), total - start)
            respond(request, audio: audio, end: end)
        } catch {
            request.finishLoading(with: URLError(.cannotDecodeContentData))
        }
        return true
    }

    private func respond(_ request: AVAssetResourceLoadingRequest, audio: YoutubeAudio, end: Int64) {
        guard !request.isCancelled, !request.isFinished, let data = request.dataRequest else { return }
        let offset = max(data.requestedOffset, data.currentOffset)
        guard offset < end else { request.finishLoading(); return }
        do {
            let bytes = try audio.readAt(offset: UInt64(offset), length: UInt32(min(256 * 1024, end - offset)))
            if request.isCancelled { return }
            guard !bytes.isEmpty else { throw URLError(.cannotDecodeContentData) }
            data.respond(with: Data(bytes))
            // Yield between chunks so cancellation and other AVFoundation
            // requests can be handled on the same serial resource queue.
            queue.async { [weak self] in self?.respond(request, audio: audio, end: end) }
        } catch {
            request.finishLoading(with: URLError(.cannotDecodeContentData))
        }
    }
}

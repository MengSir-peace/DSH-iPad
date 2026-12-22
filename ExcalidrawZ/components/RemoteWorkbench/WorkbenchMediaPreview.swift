//
//  WorkbenchMediaPreview.swift
//  ExcalidrawZ
//
//  Audio and video through AVPlayer. A file on the iPad plays directly; a file on a
//  remote host is served to AVFoundation by a resource-loader delegate that answers
//  its byte-range requests with SFTP range reads, so playback starts at once, seeking
//  works, and nothing is downloaded up front.
//

import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct WorkbenchMediaView: View {
    let item: WorkbenchMediaItem
    let tab: WorkbenchTab

    @State private var player: AVPlayer?
    /// Held for as long as the player runs: AVFoundation keeps its delegate weakly.
    @State private var streamer: WorkbenchStreamLoader?
    @State private var unplayable = false

    var body: some View {
        ZStack {
            if unplayable {
                WorkbenchDownloadView(tab: tab, reason: String(localizable: .workbenchMediaUnsupported))
            } else if let player {
                if item.isVideo {
                    WorkbenchPlayerRepresentable(player: player)
                } else {
                    audioBody(player)
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: tab.id) { await prepare() }
        .onDisappear { player?.pause() }
    }

    private func audioBody(_ player: AVPlayer) -> some View {
        VStack(spacing: 14) {
            Spacer()
            WBIconTile(systemName: "waveform", size: 96, radius: 24, iconSize: 40, foreground: WB.accent, background: WB.chip)
            Text(item.name)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(WB.text)
                .multilineTextAlignment(.center)
            Text(item.source.size.formatted(.byteCount(style: .file)))
                .font(.system(size: 14))
                .foregroundStyle(WB.text3)
            Spacer()
            WorkbenchPlayerRepresentable(player: player)
                .frame(height: 140)
        }
        .padding(24)
    }

    private func prepare() async {
        unplayable = false
        let asset: AVURLAsset
        if let url = item.localURL {
            asset = AVURLAsset(url: url)
        } else {
            let loader = WorkbenchStreamLoader(item: item)
            asset = AVURLAsset(url: loader.url)
            asset.resourceLoader.setDelegate(loader, queue: loader.queue)
            streamer = loader
        }
        // Formats AVFoundation cannot decode (and files that are not what they claim to
        // be) end up here instead of a player that shows nothing.
        guard (try? await asset.load(.isPlayable)) == true else {
            unplayable = true
            return
        }
        // Without this the ring/silent switch mutes playback.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }
}

private struct WorkbenchPlayerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

/// Serves `wbstream://` requests from range reads of a `WorkbenchByteSource`.
final class WorkbenchStreamLoader: NSObject, AVAssetResourceLoaderDelegate {
    /// Each SFTP read asks for at most this much, so a seek does not wait for a long read.
    private static let chunk: Int64 = 2 * 1024 * 1024

    let url: URL
    let queue = DispatchQueue(label: "workbench.media.stream")
    private let item: WorkbenchMediaItem
    private let contentType: String
    /// Touched on `queue` only.
    private var tasks: [AVAssetResourceLoadingRequest: Task<Void, Never>] = [:]

    init(item: WorkbenchMediaItem) {
        self.item = item
        let ext = (item.name as NSString).pathExtension.lowercased()
        // The extension in the URL helps AVFoundation pick the container.
        url = URL(string: "wbstream://media/stream.\(ext.isEmpty ? "mp4" : ext)")!
        contentType = UTType(filenameExtension: ext)?.identifier ?? UTType.mpeg4Movie.identifier
        super.init()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.scheme == "wbstream" else { return false }
        let source = item.source
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = source.size
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let size = source.size
        let start = dataRequest.requestedOffset
        let end = dataRequest.requestsAllDataToEndOfResource
            ? size
            : min(size, start + Int64(dataRequest.requestedLength))
        let chunk = Self.chunk
        let task = Task { [weak self] in
            var position = start
            do {
                while position < end, !Task.isCancelled {
                    let data = try await source.read(position, Int(min(chunk, end - position)))
                    if data.isEmpty { break }
                    position += Int64(data.count)
                    self?.queue.async { dataRequest.respond(with: data) }
                }
                if !Task.isCancelled { self?.queue.async { loadingRequest.finishLoading() } }
            } catch {
                if !Task.isCancelled { self?.queue.async { loadingRequest.finishLoading(with: error) } }
            }
            self?.queue.async { self?.tasks[loadingRequest] = nil }
        }
        tasks[loadingRequest] = task
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: loadingRequest)?.cancel()
    }

    deinit {
        tasks.values.forEach { $0.cancel() }
    }
}

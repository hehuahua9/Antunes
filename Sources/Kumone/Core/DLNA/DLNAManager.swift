#if os(iOS)
import AVFoundation
import Combine
import Foundation

/// DLNA 投送的协调中心：设备发现、投送播放、与播放器队列/进度/音量状态同步。
@MainActor
final class DLNAManager: ObservableObject {
    static let shared = DLNAManager()

    @Published private(set) var devices: [DLNADevice] = []
    @Published private(set) var connectedDevice: DLNADevice?
    @Published private(set) var isDiscovering = false
    @Published private(set) var isConnecting = false
    @Published private(set) var lastError: String?

    private enum LocalError: LocalizedError {
        case noLANAddress
        case noStream

        var errorDescription: String? {
            switch self {
            case .noLANAddress:
                return "无法获取本机局域网地址，请连接 Wi-Fi 并允许“本地网络”访问"
            case .noStream:
                return "当前歌曲的音源暂不支持 DLNA 投送"
            }
        }
    }

    private var cancellables = Set<AnyCancellable>()
    private var progressTimer: Timer?
    private var basePosition: TimeInterval = 0
    private var baseWallTime = Date()
    private var lastPublishedPosition: TimeInterval = -1
    private var suppressProgressMirror = false
    private var lastPushedTrackID: Int?
    private var lastPushedStreamURL: URL?
    private var keepAwakePlayer: AVAudioPlayer?
    private var connectGeneration = 0

    private init() {
        bindPlayer()
    }

    // MARK: - Discovery

    func discover() {
        guard !isDiscovering else { return }
        isDiscovering = true
        lastError = nil
        Task { @MainActor in
            let found = await DLNADiscovery.discover()
            self.devices = found
            self.isDiscovering = false
            if found.isEmpty {
                self.lastError = "未发现 DLNA 设备，请确认音箱/电视与手机在同一 Wi-Fi"
            }
        }
    }

    // MARK: - Connection

    func select(_ device: DLNADevice) async {
        guard device.id != connectedDevice?.id else { return }
        if let old = connectedDevice {
            let oldDevice = old
            Task { try? await DLNAControlPoint.stop(device: oldDevice) }
            stopProgressTimer()
            connectedDevice = nil
        }
        await connect(to: device)
    }

    func connect(to device: DLNADevice) async {
        guard connectedDevice?.id != device.id else { return }
        let generation = connectGeneration + 1
        connectGeneration = generation
        isConnecting = true
        lastError = nil
        defer { if generation == connectGeneration { isConnecting = false } }

        do {
            let player = PlayerService.shared
            guard let track = player.currentTrack else { throw LocalError.noStream }
            try await DLNAMediaServer.shared.start()
            guard DLNAMediaServer.shared.baseURL != nil else { throw LocalError.noLANAddress }

            let stream = await waitForStream(trackID: track.id)
            guard stream != nil else { throw LocalError.noStream }

            let startAt = player.progress
            let shouldPlay = player.isPlaying

            MuteAwarePlayer.externalOutputActive = true
            connectedDevice = device
            startKeepAwake()
            try await pushCurrentTrack(startAt: startAt, autoPlay: shouldPlay)
            guard generation == connectGeneration else { return }
            startProgressTimer()
            syncVolume()
        } catch {
            guard generation == connectGeneration else { return }
            MuteAwarePlayer.externalOutputActive = false
            stopKeepAwake()
            stopProgressTimer()
            connectedDevice = nil
            DLNAMediaServer.shared.update(source: nil)
            DLNAMediaServer.shared.stop()
            lastError = error.localizedDescription
        }
    }

    /// 停止投送并把播放交还本机。
    func disconnect() {
        guard let device = connectedDevice else { return }
        let position = currentPosition()
        let oldDevice = device
        connectGeneration += 1
        Task { @MainActor in try? await DLNAControlPoint.stop(device: oldDevice) }
        stopProgressTimer()
        stopKeepAwake()
        connectedDevice = nil
        lastPushedTrackID = nil
        lastPushedStreamURL = nil
        lastError = nil
        MuteAwarePlayer.externalOutputActive = false
        DLNAMediaServer.shared.update(source: nil)
        DLNAMediaServer.shared.stop()
        PlayerService.shared.resumeLocalPlayback(at: position)
    }

    // MARK: - Pushing media

    private func waitForStream(trackID: Int) async -> PlayerService.PlaybackStream? {
        for _ in 0..<8 {
            if let stream = PlayerService.shared.playbackStream(for: trackID) { return stream }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return nil
    }

    private func pushCurrentTrack(startAt: TimeInterval, autoPlay: Bool) async throws {
        guard let device = connectedDevice,
              let base = DLNAMediaServer.shared.baseURL,
              let track = PlayerService.shared.currentTrack,
              let stream = PlayerService.shared.playbackStream(for: track.id) else { return }

        let mime = DLNAControlPoint.mimeType(for: stream.url, format: stream.format)
        let remoteArtwork = track.album.picUrl.flatMap { URL(string: $0) }
        DLNAMediaServer.shared.update(source: .init(
            url: stream.url,
            headers: stream.headers,
            contentType: mime,
            artworkURL: remoteArtwork
        ))

        // 带上修订号，确保同一首歌重新解析出音源时渲染器也会重新拉取
        let revision = Int(Date().timeIntervalSince1970)
        let mediaURL = URL(string: "/stream?track=\(track.id)&rev=\(revision)", relativeTo: base)!
            .absoluteURL
        let artworkURL = remoteArtwork != nil
            ? URL(string: "/artwork", relativeTo: base)?.absoluteURL : nil
        let metadata = DLNAControlPoint.didlMetadata(
            title: track.name,
            artist: track.artistNames.isEmpty ? nil : track.artistNames,
            album: track.album.name.isEmpty ? nil : track.album.name,
            duration: track.duration > 0 ? track.duration : nil,
            artworkURL: artworkURL,
            resourceURL: mediaURL,
            mimeType: mime
        )

        try await DLNAControlPoint.setAVTransportURI(device: device,
                                                     uri: mediaURL.absoluteString,
                                                     metadata: metadata)
        if startAt > 1 {
            try? await DLNAControlPoint.seek(device: device, to: startAt)
        }
        if autoPlay {
            try await DLNAControlPoint.play(device: device)
        }
        basePosition = startAt
        baseWallTime = Date()
        lastPublishedPosition = startAt
        lastPushedTrackID = track.id
        lastPushedStreamURL = stream.url
    }

    // MARK: - Player state binding

    private func bindPlayer() {
        let player = PlayerService.shared

        player.$isPlaying
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in
                guard let self, let device = self.connectedDevice else { return }
                Task { @MainActor in
                    do {
                        if playing {
                            try await DLNAControlPoint.play(device: device)
                            if self.connectedDevice?.id == device.id {
                                self.baseWallTime = Date()
                                self.startProgressTimer()
                            }
                        } else {
                            self.basePosition = self.currentPosition()
                            self.stopProgressTimer()
                            try await DLNAControlPoint.pause(device: device)
                        }
                    } catch {
                        self.lastError = error.localizedDescription
                    }
                }
            }
            .store(in: &cancellables)

        player.$playbackStream
            .receive(on: DispatchQueue.main)
            .sink { [weak self] stream in
                guard let self, let device = self.connectedDevice,
                      let track = player.currentTrack,
                      stream?.trackID == track.id,
                      let stream,
                      stream.url != self.lastPushedStreamURL || track.id != self.lastPushedTrackID else {
                    return
                }
                Task { @MainActor in
                    guard self.connectedDevice?.id == device.id else { return }
                    do {
                        try await self.pushCurrentTrack(startAt: 0, autoPlay: player.isPlaying)
                        if !player.isPlaying { self.stopProgressTimer() }
                    } catch {
                        self.lastError = error.localizedDescription
                    }
                }
            }
            .store(in: &cancellables)

        player.clock.$progress
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] progress in
                guard let self, let device = self.connectedDevice,
                      !self.suppressProgressMirror else { return }
                // 只响应可见的手动跳转；DLNA 自己推进的进度由 tickProgress 维护
                guard abs(progress - self.lastPublishedPosition) > 1.5 else { return }
                self.basePosition = progress
                self.baseWallTime = Date()
                self.lastPublishedPosition = progress
                Task { @MainActor in
                    try? await DLNAControlPoint.seek(device: device, to: progress)
                }
            }
            .store(in: &cancellables)

        player.$volume
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] volume in
                guard let self, let device = self.connectedDevice else { return }
                Task { @MainActor in
                    try? await DLNAControlPoint.setVolume(
                        device: device, percent: Int((volume * 100).rounded()))
                }
            }
            .store(in: &cancellables)
    }

    private func syncVolume() {
        guard let device = connectedDevice else { return }
        let percent = Int((PlayerService.shared.volume * 100).rounded())
        Task { @MainActor in
            try? await DLNAControlPoint.setVolume(device: device, percent: percent)
        }
    }

    // MARK: - Progress clock

    private func currentPosition() -> TimeInterval {
        let raw = basePosition + max(0, Date().timeIntervalSince(baseWallTime))
        let duration = PlayerService.shared.duration
        return duration > 0 ? min(raw, duration) : raw
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickProgress() }
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func tickProgress() {
        guard connectedDevice != nil, PlayerService.shared.isPlaying else { return }
        let player = PlayerService.shared
        let position = currentPosition()
        suppressProgressMirror = true
        player.progress = position
        if let active = player.lyrics?.activeIndex(at: position),
           active != player.lyricsCursor.activeIndex {
            player.lyricsCursor.activeIndex = active
        }
        suppressProgressMirror = false
        lastPublishedPosition = position

        // 渲染器播完当前曲目时由队列推进下一首（本机解码器已暂停，不会自己触发结束通知）
        let duration = player.duration
        if duration > 0, position >= duration - 0.5 {
            stopProgressTimer()
            player.next()
        }
    }

    // MARK: - Background keep-alive

    /// 用一段循环静音维持 audio 后台模式，避免锁屏后本机 HTTP 代理被系统挂起。
    private func startKeepAwake() {
        guard keepAwakePlayer == nil else { return }
        do {
            try? AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(data: Self.silentWAV())
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            player.play()
            keepAwakePlayer = player
        } catch {
            // 保活失败只影响锁屏后投送稳定性，不影响前台播放
        }
    }

    private func stopKeepAwake() {
        keepAwakePlayer?.stop()
        keepAwakePlayer = nil
    }

    private static func silentWAV() -> Data {
        let sampleRate: UInt32 = 44_100
        let bytesPerFrame: UInt32 = 2
        let dataSize = sampleRate * bytesPerFrame // 1 秒单声道 16-bit PCM 静音
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: u32(36 + dataSize))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.append(contentsOf: u32(16))
        data.append(contentsOf: u16(1)) // PCM
        data.append(contentsOf: u16(1)) // mono
        data.append(contentsOf: u32(sampleRate))
        data.append(contentsOf: u32(sampleRate * bytesPerFrame))
        data.append(contentsOf: u16(bytesPerFrame))
        data.append(contentsOf: u16(16))
        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: u32(dataSize))
        data.append(Data(repeating: 0, count: Int(dataSize)))
        return data
    }

    private static func u16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xff), UInt8(value >> 8)]
    }

    private static func u32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xff), UInt8((value >> 8) & 0xff),
         UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)]
    }
}
#endif

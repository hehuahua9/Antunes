#if os(iOS)
import AVKit
import SwiftUI
import UIKit

/// 播放器左下角「音频输出」点开后的选择面板。
/// 保留系统 AirPlay / 蓝牙输出入口（内嵌原生 AVRoutePickerView），并在同一面板里
/// 增加局域网 DLNA 设备列表，不改动播放页本身的布局与控件。
struct AudioOutputSheet: View {
    @ObservedObject var dlna: DLNAManager
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("音频输出")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }
                    .font(.system(size: 15, weight: .medium))
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    systemSection
                    dlnaSection
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear { dlna.discover() }
    }

    private var rowBackground: Color {
        Color(uiColor: .secondarySystemGroupedBackground)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
    }

    // MARK: System route

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("系统输出")
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Theme.accent.opacity(0.15))
                    Image(systemName: "airplayaudio")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text("AirPlay / 蓝牙")
                        .font(.system(size: 14, weight: .medium))
                    Text("使用系统输出选择器")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            // 透明覆盖，整行点击都能弹出原生 AVRoutePickerView 的系统输出表
            .overlay {
                FullRowRoutePicker()
                    .opacity(0.02)
            }
        }
    }

    // MARK: DLNA devices

    private var dlnaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("DLNA 设备")
                Spacer()
                Button {
                    dlna.discover()
                } label: {
                    if dlna.isDiscovering {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .disabled(dlna.isDiscovering)
                .padding(.trailing, 4)
            }

            if let connected = dlna.connectedDevice {
                deviceRow(connected, isConnected: true)
                Button {
                    dlna.disconnect()
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "xmark.circle")
                        Text("停止投送，切回本机")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            let others = dlna.devices.filter { $0.id != dlna.connectedDevice?.id }
            if others.isEmpty && dlna.connectedDevice == nil {
                Text(dlna.isDiscovering
                     ? "正在搜索局域网内的 DLNA 设备…"
                     : "未发现设备。请确认音箱/电视与手机在同一 Wi-Fi，并已开启 DLNA / UPnP。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 6)
            } else {
                ForEach(others) { device in
                    deviceRow(device, isConnected: false)
                }
            }

            if let error = dlna.lastError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func deviceRow(_ device: DLNADevice, isConnected: Bool) -> some View {
        Button {
            Task { @MainActor in
                await dlna.select(device)
                if dlna.connectedDevice?.id == device.id { dismiss() }
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(isConnected ? AnyShapeStyle(Theme.accent)
                                          : AnyShapeStyle(Color.primary.opacity(0.08)))
                    Image(systemName: "speaker.wave.2")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isConnected ? AnyShapeStyle(.white)
                                                     : AnyShapeStyle(.primary))
                }
                .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                    Text([device.manufacturer, device.host].compactMap { $0 }
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if isConnected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(12)
            .background((isConnected ? Theme.accent.opacity(0.12) : rowBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 让原生 AVRoutePickerView 的按钮铺满整行，点击系统输出行即可弹出系统输出表。
private struct FullRowRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        FullRowRoutePickerHost()
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

private final class FullRowRoutePickerHost: UIView {
    private let picker = AVRoutePickerView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        picker.backgroundColor = .clear
        picker.tintColor = .label
        picker.activeTintColor = UIColor(Theme.accent)
        picker.prioritizesVideoDevices = false
        addSubview(picker)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        picker.frame = bounds
        for subview in picker.subviews.compactMap({ $0 as? UIButton }) {
            subview.frame = picker.bounds
        }
    }
}
#endif

import SwiftUI

/// 汽水指纹填写页：真机 device_id / install_id 自填
/// （PC 官方客户端抓包获取，手机抓不了）。存宿主本机
/// 并同步写入汽水插件 storage 约定键
/// `reportFingerprint`；未填明示可能不入账。
/// 键盘避让：ScrollView + scrollDismissesKeyboard +
/// 聚焦字段 scrollTo，数字键盘带完成键收键盘。
struct QishuiFingerprintSettingsView: View {
    @State private var deviceID = QishuiFingerprintStore.deviceID
    @State private var installID = QishuiFingerprintStore.installID
    @State private var savedNote: String?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case deviceID
        case installID
    }

    private var deviceValid: Bool { QishuiFingerprintStore.isValid(deviceID) }
    private var installValid: Bool { QishuiFingerprintStore.isValid(installID) }
    private var bothValid: Bool { deviceValid && installValid }
    private var pluginInstalled: Bool {
        PluginManager.shared.owner(ofSource: MusicProvider.qishui.rawValue) != nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.page) {
                    statusCard
                    fieldCard
                    Text("指纹从 PC 官方客户端抓包获取（device_id 与 install_id 各 16 位数字），手机端抓不了。填写后保存，宿主会同步写入汽水插件；未填写时听歌时长上报照常发送，但可能不入账。")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let savedNote {
                        Text(savedNote)
                            .font(AppFont.font(.footnote))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 120)
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.top, Theme.Spacing.xxl)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: focusedField) { _, field in
                guard let field else { return }
                withAnimation {
                    proxy.scrollTo(field, anchor: .center)
                }
            }
        }
        .navigationTitle("汽水指纹")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedField = nil }
            }
        }
        #endif
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Label(
                bothValid ? "指纹已填写" : "指纹未填写完整",
                systemImage: bothValid
                    ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(AppFont.font(.headline))
                .foregroundStyle(bothValid ? Theme.accent : .orange)
            Text(bothValid
                ? (pluginInstalled
                    ? "保存后同步写入汽水插件，上报按真机指纹入账。"
                    : "汽水插件未安装：指纹先存本机，装上插件后保存一次即同步。")
                : "未填写完整时，汽水听歌时长可能不入账。")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.page)
        .background(
            Color.primary.opacity(0.05),
            in: RoundedRectangle(
                cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    private var fieldCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            fingerprintField(
                title: "device_id",
                text: $deviceID,
                field: .deviceID,
                valid: deviceValid)
            fingerprintField(
                title: "install_id（iid）",
                text: $installID,
                field: .installID,
                valid: installValid)
            Button {
                save()
            } label: {
                Text("保存")
                    .font(AppFont.font(.body, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!bothValid)
        }
        .padding(Theme.Spacing.page)
        .background(
            Color.primary.opacity(0.05),
            in: RoundedRectangle(
                cornerRadius: Theme.Radius.sheet, style: .continuous))
    }

    @ViewBuilder
    private func fingerprintField(
        title: String,
        text: Binding<String>,
        field: Field,
        valid: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack {
                Text(title)
                    .font(AppFont.font(.subheadline, weight: .medium))
                Spacer()
                Text("\(text.wrappedValue.count)/16")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(valid ? Theme.accent : .secondary)
            }
            TextField("16 位数字", text: text)
                .font(AppFont.font(.body))
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                #endif
                .focused($focusedField, equals: field)
                .padding(.horizontal, Theme.Spacing.md)
                .frame(minHeight: 44)
                .background(
                    Color.primary.opacity(0.06),
                    in: RoundedRectangle(
                        cornerRadius: Theme.Radius.standard,
                        style: .continuous))
                .onChange(of: text.wrappedValue) { _, newValue in
                    let cleaned = QishuiFingerprintStore.sanitized(newValue)
                    if cleaned != newValue {
                        text.wrappedValue = cleaned
                    }
                }
            if !text.wrappedValue.isEmpty, !valid {
                Text("须为 16 位数字")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.orange)
            }
        }
        .id(field)
    }

    private func save() {
        focusedField = nil
        let synced = QishuiFingerprintStore.save(
            deviceID: deviceID, installID: installID)
        savedNote = synced
            ? "已保存并同步写入汽水插件。"
            : "已保存到本机；汽水插件未安装，装上后回来保存一次即同步。"
        FeedbackCenter.shared.show("汽水指纹已保存", kind: .success)
    }
}

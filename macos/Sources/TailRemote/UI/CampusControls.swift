import AppKit

/// Timestamp only. "TCP" includes LAN connections, the other four columns are
/// scoped to the configured router authority. They never imply an external test.
@MainActor
final class CampusTimeline {
    let view = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: 8)
    private let summary = HubTheme.makeLabel("", size: 11.5, weight: .medium, color: .secondaryLabelColor)
    private let headings = (0..<5).map { _ in HubTheme.makeLabel("", size: 11.5, weight: .medium) }
    private let values = (0..<5).map { _ in HubTheme.makeLabel("", size: 11, monospaced: true) }
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    init() {
        let row = HubTheme.makeStack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        row.distribution = .fillEqually
        for i in headings.indices {
            let stack = HubTheme.makeStack([headings[i], values[i]], orientation: .vertical, alignment: .centerX, spacing: 4)
            row.addArrangedSubview(stack)
        }
        view.addArrangedSubview(HubTheme.makeDivider())
        view.addArrangedSubview(summary)
        view.addArrangedSubview(row)
    }

    func update(_ history: CampusActivity.Snapshot, chinese: Bool) {
        summary.stringValue = chinese ? "最近到达时间   ·   TCP 含内网，其余为校园网入口" : "Last seen   ·   TCP includes LAN, others are campus only"
        let names = chinese ? ["TCP 连接", "打开首页", "校验通过", "请求视频", "媒体连通"]
                            : ["TCP", "Page", "Login", "Offer", "Media"]
        let dates = [history.tcp, history.page, history.auth, history.offer, history.connected]
        for i in names.indices {
            headings[i].stringValue = names[i]
            headings[i].textColor = dates[i] == nil ? .secondaryLabelColor : .systemGreen
            values[i].stringValue = dates[i].map { formatter.string(from: $0) } ?? "—"
            values[i].textColor = dates[i] == nil ? .tertiaryLabelColor : .labelColor
            values[i].toolTip = dates[i].map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .medium) }
        }
    }
}

@MainActor
enum CampusEditor {
    typealias Apply = (CampusMapping, @escaping @MainActor (String?) -> Void) -> Void

    static func present(in window: NSWindow, mapping: CampusMapping, port: UInt16,
                        interfaces: [DirectNetworkInterface], chinese: Bool, apply: @escaping Apply) {
        let alert = NSAlert()
        alert.messageText = chinese ? "校园网端口映射" : "Campus port forwarding"
        alert.informativeText = chinese
            ? "路由器需将同一外部端口的 TCP 和 UDP 转发至下方 Mac 的 \(port) 端口。这里只更改本机设置。更改地址会断开直连。"
            : "Forward both TCP and UDP to port \(port) on this Mac. This only changes the app. Changing the mapping ends direct sessions."
        alert.addButton(withTitle: chinese ? "保存" : "Save")
        alert.addButton(withTitle: chinese ? "取消" : "Cancel")
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 342, height: 146))
        let address = NSTextField(string: mapping.campusAddress)
        address.placeholderString = chinese ? "路由器的私网 IPv4" : "Router's private IPv4"
        let outside = NSTextField(string: mapping.externalPort.map(String.init) ?? "")
        outside.placeholderString = chinese ? "与本机相同 · \(port)" : "Same as Mac · \(port)"
        let lan = NSPopUpButton(frame: .zero, pullsDown: false)
        let options = interfaces.filter { CampusRoute.isPrivateIPv4($0.address) }
        lan.addItems(withTitles: options.map { "\($0.address)  ·  \($0.name)" })
        if let i = options.firstIndex(where: { $0.address == mapping.lanAddress }) {
            lan.selectItem(at: i)
        }
        let labels = chinese ? ["路由器 IP", "外部端口", "Mac 网卡"] : ["Router IP", "External port", "Mac interface"]
        for (index, field) in ([address, outside, lan] as [NSControl]).enumerated() {
            let y = CGFloat(116 - index * 35)
            let label = NSTextField(labelWithString: labels[index])
            label.frame = NSRect(x: 0, y: y + 3, width: 98, height: 19)
            field.frame = NSRect(x: 101, y: y, width: 237, height: 25)
            field.setAccessibilityLabel(labels[index])
            wrapper.addSubview(label)
            wrapper.addSubview(field)
        }
        let hint = NSTextField(wrappingLabelWithString: "")
        hint.frame = NSRect(x: 0, y: 0, width: 342, height: 38)
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor
        hint.stringValue = chinese ? "外部端口留空时随本机端口变化。主界面的端口按钮可修改本机监听端口。" :
            "Leave the external port blank to follow the local port. Edit the local port on the main card."
        wrapper.addSubview(hint)
        alert.accessoryView = wrapper
        alert.window.initialFirstResponder = address
        while alert.runModal() == .alertFirstButtonReturn {
            let ip = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = outside.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let external = UInt16(text)
            let index = lan.indexOfSelectedItem
            hint.textColor = .systemRed
            guard options.indices.contains(index) else {
                hint.stringValue = chinese ? "未找到活动的局域网网卡。" : "No active private LAN interface."
                continue
            }
            guard CampusRoute.isPrivateIPv4(ip), ip != options[index].address else {
                hint.stringValue = chinese ? "请输入不同于本机地址的私网 IPv4 地址。" : "Enter a private router IPv4 address distinct from this Mac."
                continue
            }
            guard text.isEmpty || external.map({ DirectNetworkConfig.isValidPort($0) }) == true else {
                hint.stringValue = chinese ? "外部端口无效，请核对转发规则。" : "Check the forwarded port."
                continue
            }
            apply(CampusMapping(campusAddress: ip, lanAddress: options[index].address, externalPort: external)) { error in
                guard let error else { return }
                let failure = NSAlert()
                failure.messageText = chinese ? "未更改映射" : "Mapping unchanged"
                failure.informativeText = error
                failure.beginSheetModal(for: window)
            }
            return
        }
    }
}

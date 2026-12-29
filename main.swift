import AppKit
import Darwin
import IOKit

// MARK: - 网速采样：sysctl(NET_RT_IFLIST2) 读取物理网卡与 awdl0 的累计收发字节数
//
// 路由消息按 msglen 紧凑排列（非 8 字节对齐），Swift 里不能直接 load 结构体（未对齐 UB），
// 必须按字节拷贝读取。偏移实测并与 netstat -ib 数值比对一致：
//   if_msghdr2：msglen=u16@+0, type=u8@+3, ibytes=u64@+96, obytes=u64@+104
//   sockaddr_dl：nlen=u8@+165, 接口名字符在 +168 起 nlen 个字节
//   （macOS 15 实测 msglen=160；macOS 26 实测 msglen=180，多出的字段在尾部，上述偏移未变）
// 注意：macOS 26 内核把 ibytes/obytes 当 32 位计数器写入（高 32 位恒为 0），
// 累计值在 4.29GB(2³²) 处回绕——所以速度必须用 wrapDelta32() 做回绕减法，
// 且绝对值只用于展示/调试，不可直接当真实累计量。

func currentBytes() -> (rx: Int64, tx: Int64) {
    var rx: Int64 = 0
    var tx: Int64 = 0

    @inline(__always)
    func readLE<T: FixedWidthInteger>(_ base: UnsafeMutableRawPointer, _ offset: Int, _ type: T.Type) -> T {
        var result = T.zero
        withUnsafeMutableBytes(of: &result) { dst in
            dst.copyBytes(from: UnsafeRawBufferPointer(
                start: base.advanced(by: offset), count: MemoryLayout<T>.size))
        }
        return result
    }

    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    var length = 0
    guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return (0, 0) }

    let buffer = UnsafeMutableRawPointer.allocate(
        byteCount: length, alignment: MemoryLayout<Int64>.alignment)
    defer { buffer.deallocate() }
    guard sysctl(&mib, 6, buffer, &length, nil, 0) == 0 else { return (0, 0) }

    var offset = 0
    while offset + 4 <= length {
        let msglen = Int(readLE(buffer, offset, UInt16.self))
        let type = readLE(buffer, offset + 3, UInt8.self)
        guard msglen > 0, offset + msglen <= length else { break }

        if type == RTM_IFINFO2 {
            let nlen = Int(readLE(buffer, offset + 165, UInt8.self))
            let name = nlen > 0 && nlen < 32
                ? String(decoding: Data(bytes: buffer.advanced(by: offset + 168), count: nlen), as: UTF8.self)
                : ""
            // 统计 en* 物理网卡 + awdl0（AirDrop/接力/随航的专用直连链路）。
            // utun* 仍排除：VPN(ClashX TUN) 流量已在底层物理网卡计过，避免双重计数。
            // llw0(Wi-Fi Aware)/bridge0(互联网共享)/anpi*(内部聚合) 无独立流量或会重复计数，一并排除。
            let isPhysicalEN = name.hasPrefix("en") && name.dropFirst(2).allSatisfy(\.isNumber)
            if isPhysicalEN || name == "awdl0" {
                rx += Int64(bitPattern: readLE(buffer, offset + 96, UInt64.self))
                tx += Int64(bitPattern: readLE(buffer, offset + 104, UInt64.self))
            }
        }
        offset += msglen
    }
    return (rx, tx)
}

/// 计数器差分：只取低 32 位做回绕减法（&-）。
/// 内核计数器在 2³² 处回绕且高 32 位恒为 0，只要单次采样间隔流量 < 4.29GB
/// （即网速 < ~17Gbit/s），差分结果就与真实增量完全一致；老系统真 64 位计数器同样适用。
func wrapDelta32(_ now: Int64, _ prev: Int64) -> Int64 {
    let mask = UInt32(0xFFFF_FFFF)
    return Int64((UInt32(truncatingIfNeeded: now) & mask) &- (UInt32(truncatingIfNeeded: prev) & mask))
}

// MARK: - 速度格式化：KB/s 与 ≥10MB/s 整数；1MB~9.9MB 保留 1 位小数
// 0~999 KB/s 显示整数 KB/s；1000KB/s~9.9MB/s 显示 1 位小数 MB/s；≥10MB/s 整数 MB/s；≥1000MB/s 再换整数 GB/s
// 例：0KB/s  5KB/s  999KB/s  1.0MB/s  9.9MB/s  10MB/s  200MB/s  1GB/s

func formatSpeed(_ bytesPerSec: Double) -> String {
    let kb = max(0, bytesPerSec) / 1024.0
    if kb < 1000 {
        return "\(Int(kb.rounded()))KB/s"
    }
    let mb = kb / 1024.0
    // 1MB~9.9MB 保留 1 位小数（粒度有意义）；≥10MB 用整数即可；不足 1MB(≈1000-1023KB)也走小数，四舍五入显示。
    if mb < 9.95 {
        return String(format: "%.1fMB/s", mb)
    }
    // 整数上限 999，以 999.5 为界避免四舍五入出 "1000MB/s" 撑破状态栏预留宽度
    if mb < 999.5 {
        return "\(Int(mb.rounded()))MB/s"
    }
    let gb = mb / 1024.0
    return "\(Int(gb.rounded()))GB/s"
}

// MARK: - 功耗格式化：最多 1 位小数，整数去掉 .0（9.2W / 30W / 0W）

func formatWatts(_ watts: Double) -> String {
    guard watts.isFinite else { return "0W" }
    let clamped = min(max(watts, 0), 999.9)
    let tenths = Int((clamped * 10).rounded())
    if tenths % 10 == 0 { return "\(tenths / 10)W" }
    return String(format: "%.1fW", Double(tenths) / 10)
}

// MARK: - SMC 功耗采样：AppleSMC 的 PSTR / PDTR（免 root）
//
// AppleSMC 用户客户端只接受固定的 80 字节 SMCKeyData_t（64 位布局），字段偏移：
//   key(u32)@0, keyInfo.dataSize(u32)@28, keyInfo.dataType(u32)@32,
//   result(u8)@40, data8(u8)@42, bytes[32]@48
// 这里用 [UInt8] 手工读写，避免 Swift 结构体布局/对齐与 C 不一致。
// PSTR = Total System Power（系统自身功耗）；PDTR = DC 输入功率（适配器输入，含充电）。
// 两个 key 都是未公开 SMC key，且可能因机型/系统版本缺失；读不到时返回 nil。
//
// 电池充电功率不走 SMC：Apple Silicon 上 PPBR 是电池放电轨读数，充电时并不可靠，
// 因此改为读取 AppleSmartBattery 的 Amperage × Voltage，并以 IsCharging 判断是否在充电。

final class PowerSampler {
    private var connection: io_connect_t = 0
    private var knownKeySizes: [String: UInt32] = [:]

    private static let structSize = 80
    private static let kernelIndexSMC: UInt32 = 2
    private static let cmdReadBytes: UInt8 = 5
    private static let cmdReadKeyInfo: UInt8 = 9
    private static let offKey = 0
    private static let offDataSize = 28
    private static let offDataType = 32
    private static let offResult = 40
    private static let offData8 = 42
    private static let offBytes = 48
    private static let floatType: UInt32 = 0x666c_7420   // "flt "

    init() { openIfNeeded() }
    deinit { close() }

    func systemPowerWatts() -> Double? { readFloat("PSTR").map(Double.init) }
    func adapterPowerWatts() -> Double? { readFloat("PDTR").map(Double.init) }

    func close() {
        guard connection != 0 else { return }
        IOServiceClose(connection)
        connection = 0
    }

    private func openIfNeeded() {
        guard connection == 0 else { return }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return }
        connection = conn
    }

    private func readFloat(_ key: String) -> Float? {
        openIfNeeded()
        guard connection != 0 else { return nil }

        let size: UInt32
        if let cached = knownKeySizes[key] {
            size = cached
        } else {
            guard let info = readKeyInfo(key),
                  info.size == 4,
                  info.type == Self.floatType else { return nil }
            size = info.size
            knownKeySizes[key] = size
        }
        guard size == 4 else { return nil }

        var input = [UInt8](repeating: 0, count: Self.structSize)
        writeUInt32(Self.packKey(key), to: &input, at: Self.offKey)
        writeUInt32(size, to: &input, at: Self.offDataSize)
        input[Self.offData8] = Self.cmdReadBytes
        guard let output = call(input), output[Self.offResult] == 0 else { return nil }

        // Apple Silicon 的 SMC flt 为小端 IEEE-754；PSTR/PDTR 均走这一分支。
        let bits = UInt32(output[Self.offBytes])
            | UInt32(output[Self.offBytes + 1]) << 8
            | UInt32(output[Self.offBytes + 2]) << 16
            | UInt32(output[Self.offBytes + 3]) << 24
        let watts = Float(bitPattern: bits)
        guard watts.isFinite, watts >= 0, watts < 1000 else { return nil }
        return watts
    }

    private func readKeyInfo(_ key: String) -> (size: UInt32, type: UInt32)? {
        var input = [UInt8](repeating: 0, count: Self.structSize)
        writeUInt32(Self.packKey(key), to: &input, at: Self.offKey)
        input[Self.offData8] = Self.cmdReadKeyInfo
        guard let output = call(input) else { return nil }
        return (readUInt32(output, at: Self.offDataSize),
                readUInt32(output, at: Self.offDataType))
    }

    private func call(_ input: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: Self.structSize)
        var outputSize = Self.structSize
        let kr = input.withUnsafeBytes { inputRaw in
            output.withUnsafeMutableBytes { outputRaw in
                IOConnectCallStructMethod(
                    connection, Self.kernelIndexSMC,
                    inputRaw.baseAddress, Self.structSize,
                    outputRaw.baseAddress, &outputSize)
            }
        }
        return kr == KERN_SUCCESS ? output : nil
    }

    private static func packKey(_ key: String) -> UInt32 {
        var value: UInt32 = 0
        for byte in key.utf8 { value = (value << 8) | UInt32(byte) }
        return value
    }

    private func writeUInt32(_ value: UInt32, to bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }
}

// MARK: - 电池充电功率：AppleSmartBattery 的电压 × 电流（未充电时为 0W）

func batteryChargingWatts() -> Double? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }

    // 一次取回电池属性字典，替代原先 3~4 次独立 IORegistryEntryCreateCFProperty 往返。
    var cfProps: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(service, &cfProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let dict = cfProps?.takeRetainedValue() as? [String: Any] else { return nil }

    // 电池供电、充满、优化充电暂停都算「未充电」→ 统一显示 0W
    guard (dict["IsCharging"] as? NSNumber)?.boolValue == true else { return 0 }
    guard let voltageMV = (dict["Voltage"] as? NSNumber)?.doubleValue, voltageMV > 0 else { return nil }
    let currentMA = (dict["Amperage"] as? NSNumber)?.doubleValue
        ?? (dict["InstantAmperage"] as? NSNumber)?.doubleValue ?? 0
    // 适配器功率不足时系统可能仍报 IsCharging，但电流为负（实际在放电）→ 按 0W 处理
    guard currentMA > 0 else { return 0 }
    return currentMA * voltageMV / 1_000_000
}

// MARK: - 菜单排版：原生 NSMenuItem + 段落制表位（tab stop）
//
// 不再用「补空格」凑对齐——空格排版依赖字体实测宽度，换机器/换系统版本就会错位。
// 现在整行是一个原生 attributedTitle，三列由 NSParagraphStyle.tabStops 定义：
//   第 1 列左对齐（进程名），第 2、3 列右对齐（下载/上传速度）。
// 右对齐制表位的语义是「文字右缘落在该位置」，因此每行段落宽度恒等于最后一个制表位，
// 菜单宽度天然固定（与原来「钉住列宽」的目的一致，但不再需要任何实测补偿）。
//
// 字体用系统自带的 SF Mono（monospacedSystemFont），无需随包分发字体文件。

// 菜单字体：表格/数值用 SF Mono 11pt；功耗行标签与标题行用系统字体。
let menuFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
let menuFooterFont = NSFont.menuFont(ofSize: 13)

/// 菜单图标槽位宽度（系统菜单项的图标列固定 16pt）。
let menuIconTargetSize: CGFloat = 16
/// 功耗行图标里图形本身的高度：不超过「系统运行功耗」这行文字的墨迹高度（实测 11.75pt）。
/// 画布仍是 16pt，所以缩小图标不会让文字左移。
let menuPowerIconInkSize: CGFloat = 11.5
/// 标题行 logo 尺寸（与标题文字视觉高度相当）。
let menuLogoSize: CGFloat = 15

private func measuredWidth(_ s: String) -> CGFloat {
    NSAttributedString(string: s, attributes: [.font: menuFont]).size().width
}

// MARK: 菜单宽度与标题行

/// 标题行左侧内边距：让 logo 与功耗行图标列左缘对齐。
/// 视图原点比菜单左缘靠内约 9pt（系统菜单项的内边距），实测 logo 落在 12pt 处即与图标列齐。
let menuHeaderLeadingInset: CGFloat = 12
/// 标题行右侧内边距。
let menuHeaderTrailingInset: CGFloat = 14
/// 标题行高度。
let menuHeaderHeight: CGFloat = 30
/// 标题字号：与系统菜单栏/状态栏同量级（13pt），不再放大。
let menuHeaderFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
/// 标题行里 logo 与标题文字之间的间距（layout 与 draw 共用）。
let menuHeaderLogoTitleGap: CGFloat = 6
/// 两枚胶囊（VPN / 退出）之间的间距。
let menuHeaderPillGap: CGFloat = 6
/// 胶囊高度：VPN 与退出两枚一致（18pt）。
let menuHeaderVpnPillHeight: CGFloat = 18
/// 胶囊内左右内边距（两枚胶囊共用，内容各自居中）。
let menuHeaderPillPadding: CGFloat = 7
/// 胶囊内「VPN」与圆点的间距。
let menuHeaderVpnPillDotGap: CGFloat = 4
/// 胶囊内圆点直径。
let menuHeaderVpnPillDotSize: CGFloat = 6
/// 标题行两枚胶囊（VPN / 退出）共用的文字字体：系统字体 11pt regular。
/// 用 regular 而不是 medium：同字号下 SF Pro 的大写拉丁字母（VPN）比苹方汉字（退出）
/// 笔画明显更粗，medium 时实测笔画 3px vs 2px，看起来就像 VPN 被加粗了；
/// 统一降到 regular 后两者都是 2px，源码与视觉都一致。
let menuHeaderPillFont = NSFont.systemFont(ofSize: 11, weight: .regular)
/// 两枚胶囊共用的宽度：取内容更宽的那一枚（VPN = 文字 + 间距 + 圆点）再加左右内边距。
/// 宽度一致后两枚胶囊视觉上等宽，内部内容各自水平居中。
let menuHeaderPillWidth: CGFloat = {
    let vpnW = ("VPN" as NSString).size(withAttributes: [.font: menuHeaderPillFont]).width
    let exitW = ("退出" as NSString).size(withAttributes: [.font: menuHeaderPillFont]).width
    let vpnNeed = ceil(vpnW) + menuHeaderVpnPillDotGap + menuHeaderVpnPillDotSize + menuHeaderPillPadding * 2
    let exitNeed = ceil(exitW) + menuHeaderPillPadding * 2
    return max(vpnNeed, exitNeed)
}()

/// VPN 状态（联动本机 mihomo 内核）：标题行里的小圆点颜色。
enum VpnStatus: String {
    case off      // 灰：未打开 VPN
    case running  // 绿：正常运行中
    case failed   // 红：运行失败

    var dotColor: NSColor {
        switch self {
        case .running: return .systemGreen
        case .failed:  return .systemRed
        case .off:     return .systemGray
        }
    }

    var label: String {
        switch self {
        case .running: return "VPN 运行中"
        case .failed:  return "VPN 运行失败"
        case .off:     return "VPN 未打开"
        }
    }

    /// 开关胶囊的悬停提示（说明点击后会做什么）
    var switchToolTip: String {
        switch self {
        case .running: return "VPN 运行中 · 点击关闭"
        case .failed:  return "VPN 运行失败 · 点击重启"
        case .off:     return "VPN 未打开 · 点击开启"
        }
    }
}

/// 活动监视器路径（系统固定位置）。
let activityMonitorPath = "/System/Applications/Utilities/Activity Monitor.app"

/// 菜单内容区宽度（标题列起点 → 最后一个右对齐制表位）。
func menuContentWidth(nameW: CGFloat) -> CGFloat {
    let stops = menuTabStops(nameW: nameW)
    return stops.last?.location ?? 0
}

/// 标题行视图：logo + NetSpeed，右侧「退出」胶囊按钮。
/// 这是菜单里唯一的自定义视图——原生菜单项无法把控件贴到最右缘。
/// VPN 开关胶囊：文字「VPN」+ 状态圆点，点击切换 VPN 开/关。
/// 三种状态：绿 = 运行中、红 = 运行失败、灰 = 未打开。
final class VpnSwitchButton: NSButton {
    var status: VpnStatus = .off {
        didSet {
            toolTip = status.switchToolTip
            needsDisplay = true
        }
    }
    var onClick: (() -> Void)?
    private var hovered = false
    private var pressed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        title = ""
        target = self
        action = #selector(tapped)
        toolTip = status.switchToolTip
        // 与 ExitPillButton 一样走 layer 渲染：否则文字走非图层化路径，
        // 抗锯齿更重，视觉上「VPN」会比「退出」显粗
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        pressed = true; needsDisplay = true
        super.mouseDown(with: event)          // 交给 NSButton 处理点击与 action
        pressed = false; needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: radius, yRadius: radius)
        // 与「退出」胶囊按钮同款：默认透明底 + separatorColor 描边；悬停时 controlAccentColor 填充
        if hovered {
            NSColor.controlAccentColor.withAlphaComponent(pressed ? 0.75 : 1.0).setFill()
            path.fill()
        } else {
            NSColor.clear.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 1
            path.stroke()
        }

        // 「VPN」+ 圆点作为一组整体水平居中（与「退出」文字居中方式一致）
        let label = "VPN" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: menuHeaderPillFont,
            .foregroundColor: hovered ? NSColor.white : NSColor.secondaryLabelColor,
        ]
        let labelSize = label.size(withAttributes: attrs)
        let contentW = labelSize.width + menuHeaderVpnPillDotGap + menuHeaderVpnPillDotSize
        let contentX = (bounds.width - contentW) / 2
        label.draw(at: NSPoint(x: contentX,
                               y: (bounds.height - labelSize.height) / 2),
                   withAttributes: attrs)

        // 状态圆点：绿 = 运行中，红 = 运行失败，灰 = 未打开
        let dotRect = NSRect(x: contentX + labelSize.width + menuHeaderVpnPillDotGap,
                             y: (bounds.height - menuHeaderVpnPillDotSize) / 2,
                             width: menuHeaderVpnPillDotSize,
                             height: menuHeaderVpnPillDotSize)
        status.dotColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
    }

    @objc private func tapped() { onClick?() }

    /// 胶囊尺寸：与「退出」胶囊等宽（menuHeaderPillWidth）、等高。
    static func pillSize() -> NSSize {
        NSSize(width: menuHeaderPillWidth, height: menuHeaderVpnPillHeight)
    }
}

/// 标题行视图：logo + NetSpeed，右侧 VPN 开关胶囊 + 「退出」胶囊按钮（最右）。
/// 这是菜单里唯一的自定义视图——原生菜单项无法把控件贴到最右缘。
final class MenuHeaderView: NSView {
    private let titleLabel = NSTextField(labelWithString: "NetSpeed")
    private let closeButton = ExitPillButton()
    private let vpnSwitch = VpnSwitchButton()
    private let onClose: () -> Void
    private let onToggleVpn: () -> Void

    init(contentWidth: CGFloat,
         vpnStatus: VpnStatus,
         onClose: @escaping () -> Void,
         onToggleVpn: @escaping () -> Void) {
        self.onClose = onClose
        self.onToggleVpn = onToggleVpn
        super.init(frame: NSRect(x: 0, y: 0,
                                 width: contentWidth + menuHeaderLeadingInset + menuHeaderTrailingInset,
                                 height: menuHeaderHeight))
        autoresizingMask = [.width]

        // 标题：与系统菜单同字号（13pt），略加粗
        titleLabel.font = menuHeaderFont
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        // VPN 开关胶囊：点击切换开/关
        vpnSwitch.status = vpnStatus
        vpnSwitch.onClick = { [weak self] in self?.onToggleVpn() }
        addSubview(vpnSwitch)

        // 退出按钮：文字「退出」+ 胶囊外框，灰色字体，悬停高亮
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.toolTip = "退出 NetSpeed"
        addSubview(closeButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override func layout() {
        super.layout()
        let h = bounds.height
        let buttonH: CGFloat = menuHeaderVpnPillHeight
        let buttonW: CGFloat = menuHeaderPillWidth
        let gapLogoTitle = menuHeaderLogoTitleGap

        // 右侧两枚胶囊：退出按钮在最右，VPN 开关在它左侧
        let pillSize = VpnSwitchButton.pillSize()
        let buttonX = bounds.width - menuHeaderTrailingInset - buttonW
        closeButton.frame = NSRect(x: buttonX,
                                   y: (h - buttonH) / 2,
                                   width: buttonW, height: buttonH)
        vpnSwitch.frame = NSRect(x: buttonX - menuHeaderPillGap - pillSize.width,
                                 y: (h - pillSize.height) / 2,
                                 width: pillSize.width, height: pillSize.height)

        // logo 与标题整体靠左：logo 紧贴菜单左内边距（menuHeaderLeadingInset = 0）
        let titleX = menuHeaderLeadingInset + menuLogoSize + gapLogoTitle
        let titleH: CGFloat = 17
        // 标题标签只占文字本身的宽度，不延伸到右侧按钮区
        let titleW = (titleLabel.stringValue as NSString)
            .size(withAttributes: [.font: menuHeaderFont]).width
        // NSTextField 的 cell 自带约 2pt 内边距，宽度要多给一点，否则文字会被截断成「NetSpe…」
        titleLabel.frame = NSRect(x: titleX,
                                  y: (h - titleH) / 2,
                                  width: min(ceil(titleW) + 5, max(0, closeButton.frame.minX - 8 - titleX)),
                                  height: titleH)
    }

    /// logo 画在标题左侧（自己绘制，避免 NSImageView 对 SVG 的处理差异）。
    override func draw(_ dirtyRect: NSRect) {
        guard let logo = menuLogoImage else { return }
        let logoRect = NSRect(x: menuHeaderLeadingInset,
                              y: (bounds.height - menuLogoSize) / 2,
                              width: menuLogoSize, height: menuLogoSize)
        // 模板图只有画在系统控件里才会被自动着色，直接 draw 会保留 SVG 原本的白色，
        // 浅色外观下就看不见了。这里按绘制时的外观把它染成 labelColor。
        Self.tintedTemplate(logo, color: .labelColor)
            .draw(in: logoRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    func updateVpnStatus(_ status: VpnStatus) {
        if vpnSwitch.status != status { vpnSwitch.status = status }
    }

    /// 把单色图染成指定颜色。logo 是单色形状，所以不需要单独的深色资源。
    /// 用 drawingHandler 而不是 lockFocus：handler 在实际绘制时才执行，
    /// `labelColor` 会按当时的绘制外观解析，浅色/深色自动跟随，也不用缓存。
    private static func tintedTemplate(_ image: NSImage, color: NSColor) -> NSImage {
        let size = image.size
        return NSImage(size: size, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    @objc private func closeTapped() {
        // 菜单处于 tracking 模式，直接 terminate 可能被吞；先结束菜单跟踪再退出。
        enclosingMenuItem?.menu?.cancelTracking()
        onClose()
    }
}

/// 「退出」胶囊按钮：自绘圆角边框与悬停底色。
/// 不用 NSButton 的 bezel——无边框样式会把 layer 的底色/描边一并吃掉，且高亮行为不可控。
final class ExitPillButton: NSButton {
    private var hovered = false
    private var pressed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        title = ""
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        pressed = true; needsDisplay = true
        super.mouseDown(with: event)          // 交给 NSButton 处理点击与 action
        pressed = false; needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: radius, yRadius: radius)
        if hovered {
            NSColor.controlAccentColor.withAlphaComponent(pressed ? 0.75 : 1.0).setFill()
            path.fill()
        } else {
            NSColor.clear.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 1
            path.stroke()
        }

        let text = "退出" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: menuHeaderPillFont,
            .foregroundColor: hovered ? NSColor.white : NSColor.secondaryLabelColor,
        ]
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                              y: (bounds.height - size.height) / 2),
                  withAttributes: attrs)
    }
}

// 列宽：速度列按最坏情况恒定预留（"999MB/s↓" 是 formatSpeed 最宽输出），
// 进程名列在【菜单打开瞬间】按当时最宽进程名测一次并钉住，打开期间不变 → 右缘不跳动。
/// 进程名列宽上限（防极端长名撑爆菜单）：20 个 CJK 字符宽，超出截断加 "…"
let menuNameMaxW = measuredWidth(String(repeating: "中", count: 20))
/// 速度列固定宽："999MB/s↓"——formatSpeed 各分支的最宽输出
let menuSpeedFieldW = ceil(measuredWidth("999MB/s↓"))
/// 列间空隙：制表位之间的最小间隔
let menuGapW = 6 * measuredWidth(" ")

/// 三列的制表位位置（相对行内容左缘）。第 1 列无制表位，天然左对齐。
func menuTabStops(nameW: CGFloat) -> [NSTextTab] {
    let stop2 = nameW + menuGapW + menuSpeedFieldW
    let stop3 = stop2 + menuGapW + menuSpeedFieldW
    return [NSTextTab(textAlignment: .right, location: stop2),
            NSTextTab(textAlignment: .right, location: stop3)]
}

/// 三列内容的段落样式。制表位位置相对标题列左缘（即系统摆好图标之后的起点），
/// 因此所有行——无论有没有图标——三列的相对位置都完全一致。
func menuRowStyle(nameW: CGFloat) -> NSParagraphStyle {
    let p = NSMutableParagraphStyle()
    p.tabStops = menuTabStops(nameW: nameW)
    return p
}

/// 超宽字符串按字符逐个实测截断，补 "…"，保证结果宽度不超过 targetWidth
private func truncateToWidth(_ s: String, targetWidth: CGFloat) -> String {
    if measuredWidth(s) <= targetWidth { return s }
    var result = ""
    for ch in s {
        if measuredWidth(result + String(ch) + "…") > targetWidth { break }
        result.append(ch)
    }
    return result + "…"
}

/// 项目 logo：SVG 由 AppKit 直接加载，栅格化成模板图。
/// 资源查找顺序：app bundle 内 → 可执行文件同级 Resources → 仓库 docs 目录（开发时直接跑二进制）。
let menuLogoImage: NSImage? = {
    let candidates: [URL?] = [
        Bundle.main.url(forResource: "netspeed-logo", withExtension: "svg"),
        Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/netspeed-logo.svg"),
        URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .appendingPathComponent("netspeed-logo.svg"),
    ]
    for case let url? in candidates where FileManager.default.fileExists(atPath: url.path) {
        if let svg = NSImage(contentsOf: url) {
            return menuSymbolImage(svg, accessibilityDescription: "NetSpeed",
                                   pointSize: 16, targetSize: menuLogoSize)
        }
    }
    return nil
}()

// MARK: - 状态栏渲染：把两行文字画成 NSImage 交给状态栏按钮
//
// 按钮对「图片内容」使用系统原生的毛玻璃高亮与标准左右留白（和 WiFi/电池一致）。
// 字体真实行高（8.5pt ≈ 11pt），系统自动垂直居中；箭头在文字右侧，两行右对齐。

enum StatusRenderer {
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)
    static let horizontalPad: CGFloat = 0.0             // 两侧留白=0；剩余空隙来自"为三位数预留的固定宽"(防跳动)
    static let lineHeight: CGFloat = 11                 // 固定行高
    static let textGap: CGFloat = 3                     // 文字与箭头之间固定间隔

    // 预留最宽字符串：MB/s 整数上限 999 → 最宽为 999MB/s（GB/s 位数相同）。
    private static let maxTextWidth: CGFloat = ceil(("999MB/s" as NSString).size(withAttributes: [.font: font]).width)
    private static let arrowWidth: CGFloat = ceil(max(
        ("↑" as NSString).size(withAttributes: [.font: font]).width,
        ("↓" as NSString).size(withAttributes: [.font: font]).width))

    // 固定内容宽度 = 最宽文字 + 间隔 + 箭头；图片宽度恒定 → 左侧图标不跳动。
    // 文字块右对齐（右缘固定在间隔左侧），三位数时向左扩展，箭头始终贴右缘不动
    static let fixedContentWidth: CGFloat = maxTextWidth + textGap + arrowWidth

    private static func attributedText(_ s: String, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    }

    static func image(up: String, down: String) -> NSImage {
        let width = fixedContentWidth + horizontalPad * 2
        let height = ceil(lineHeight * 2)
        let y0 = (height - lineHeight * 2) / 2
        let arrowRightX = width - horizontalPad - arrowWidth   // 箭头右缘固定
        let valueRightX = arrowRightX - textGap                // 文字右缘固定

        return NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
            drawRow(value: up, arrow: "↑",
                    y: y0, valueRightX: valueRightX, arrowRightX: arrowRightX)
            drawRow(value: down, arrow: "↓",
                    y: y0 + lineHeight, valueRightX: valueRightX, arrowRightX: arrowRightX)
            return true
        }
    }

    // 箭头与数值同色（labelColor：深色菜单栏为白、浅色菜单栏为黑，随系统外观自适应）
    private static func drawRow(value: String, arrow: String,
                                y: CGFloat, valueRightX: CGFloat, arrowRightX: CGFloat) {
        let valueAttr = attributedText(value, color: .labelColor)
        let arrowAttr = attributedText(arrow, color: .labelColor)
        // 文字右对齐：从右缘向左画（三位数时向左扩展），箭头贴右缘固定
        valueAttr.draw(at: NSPoint(x: valueRightX - valueAttr.size().width, y: y))
        arrowAttr.draw(at: NSPoint(x: arrowRightX, y: y))
    }
}

// MARK: - 单个进程的实时速度

struct ProcSpeed {
    let name: String
    let down: Double   // B/s
    let up: Double     // B/s
    var total: Double { down + up }
}

/// 不可点击的整行透明占位图：让原生菜单项照常走「图标列 + 标题列」布局，
/// 但视觉上只留标题。进程行用它，保证所有行的标题左缘来自同一套系统布局。
let menuInvisibleIcon: NSImage = {
    let img = NSImage(size: NSSize(width: 16, height: 16))
    img.isTemplate = true
    return img
}()

/// 菜单图标：把任意矢量图（SF Symbol / SVG）栅格化成位图模板图，并裁到图形实际边界后铺满目标尺寸。
///
/// 两个必须这么做的原因：
/// 1. 菜单项的 image 槽位不渲染 SF Symbol 的矢量表示（实测整枚图标不显示），只有位图能显示。
/// 2. 符号自带大量内边距（bolt.fill 在 13pt 画布里图形只有约 4×6pt），
///    直接按画布缩放会显得很小；因此先量出图形的实际像素边界，裁掉留白再放大。
/// isTemplate = true 让图标跟随标题颜色（高亮时变白）。
/// - Parameters:
///   - targetSize: 画布边长，即菜单图标槽位的宽度。必须保持 16pt，
///     否则槽位变窄会让标题整体左移，功耗行就与进程行的第一列对不齐了。
///   - inkSize: 图形本身（墨迹）的边长。想让图标看起来小一点就调这个，而不是调 targetSize。
func menuSymbolImage(_ source: NSImage,
                      accessibilityDescription: String,
                      pointSize: CGFloat = 13,
                      targetSize: CGFloat = menuIconTargetSize,
                      inkSize: CGFloat? = nil) -> NSImage? {
    let ink = inkSize ?? targetSize
    // SF Symbol 需要按 pointSize 配置；SVG 等普通图没有 symbol 配置，保持原样。
    let sym = source.withSymbolConfiguration(
        NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)) ?? source

    // 1) 高分辨率渲染到 probe 画布，量出墨迹边界（裁掉符号自带的内边距）
    let probeSide: CGFloat = 96
    let probePx = Int(probeSide)
    guard let probe = NSBitmapImageRep(bitmapDataPlanes: nil,
                                       pixelsWide: probePx, pixelsHigh: probePx,
                                       bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    // 同 out：size 必须在创建 context 之前设好
    probe.size = NSSize(width: probeSide, height: probeSide)
    guard let probeCtx = NSGraphicsContext(bitmapImageRep: probe) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = probeCtx
    let s = sym.size
    let fit = min(probeSide / max(s.width, 0.01), probeSide / max(s.height, 0.01))
    let pw = s.width * fit, ph = s.height * fit
    drawImage(sym, in: NSRect(x: (probeSide - pw) / 2, y: (probeSide - ph) / 2, width: pw, height: ph))
    NSGraphicsContext.restoreGraphicsState()

    let bbox = inkBounds(probe)
    guard bbox.width > 0, bbox.height > 0 else { return nil }

    // 2) 按墨迹边界裁剪（裁的是像素，因此用像素坐标），再等比放大到墨迹目标尺寸
    let scale: CGFloat = 3
    let px = Int(targetSize * scale)
    let inkPx = Int(ink * scale)
    let srcW = bbox.width, srcH = bbox.height
    let scaleFit = min(CGFloat(inkPx) / srcW, CGFloat(inkPx) / srcH)
    let dw = srcW * scaleFit / scale, dh = srcH * scaleFit / scale

    guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    // 必须在创建 NSGraphicsContext 之前设 size：上下文按创建时刻的 rep.size 决定坐标系，
    // 先建上下文再改 size 会让绘制按旧的像素尺寸（48pt）布局，图形只剩 1/3 大。
    out.size = NSSize(width: targetSize, height: targetSize)
    guard let outCtx = NSGraphicsContext(bitmapImageRep: out) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = outCtx
    outCtx.cgContext.interpolationQuality = .high
    // 直接从 probe 位图按墨迹矩形取像素绘制：一步完成「裁剪 + 缩放」，
    // 不经过 CGImage.cropping，避免两个坐标系来回换算出错。
    if let probeCG = probe.cgImage, let cropped = probeCG.cropping(to: bbox) {
        outCtx.cgContext.draw(cropped,
                              in: CGRect(x: (targetSize - dw) / 2, y: (targetSize - dh) / 2,
                                         width: dw, height: dh))
    }
    NSGraphicsContext.restoreGraphicsState()

    let img = NSImage(size: NSSize(width: targetSize, height: targetSize))
    img.addRepresentation(out)
    img.isTemplate = true
    return img
}

private var cachedMenuIcons: [String: NSImage] = [:]

/// 功耗行三个图标是固定名称，裁墨迹只需在首次用到时算一次，之后直接复用。
func cachedMenuSymbolImage(_ name: String, inkSize: CGFloat) -> NSImage? {
    let key = "\(name)#\(inkSize)"
    if let cached = cachedMenuIcons[key] { return cached }
    let image = menuSymbolImage(name, accessibilityDescription: "", inkSize: inkSize)
    if let image { cachedMenuIcons[key] = image }
    return image
}

/// SF Symbol 便捷入口。
func menuSymbolImage(_ name: String,
                     accessibilityDescription: String,
                     pointSize: CGFloat = 13,
                     targetSize: CGFloat = menuIconTargetSize,
                     inkSize: CGFloat? = nil) -> NSImage? {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription) else {
        return nil
    }
    return menuSymbolImage(base, accessibilityDescription: accessibilityDescription,
                           pointSize: pointSize, targetSize: targetSize, inkSize: inkSize)
}

/// 把图像画进当前上下文。直接调 NSImageRep.draw(in:)——既支持 SVG 矢量缩放到小位图，
/// 又绝不触发 NSImage.cgImage(forProposedRect:)（后者会按 SVG 原始尺寸 1144×1590px
/// 生成一张 ~14MB 的 CGImage 并常驻缓存，导致菜单栏小图标占用 14MB 内存）。
private func drawImage(_ image: NSImage, in rect: NSRect) {
    if let rep = image.representations.first {
        rep.draw(in: rect)
    } else {
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
}

/// 位图里不透明像素的边界（用于裁掉图形周围留白）。
/// 用 `colorAt` 读取而非直接读 dataProvider 缓冲区：后者在刚绘制完的位图上可能还是旧数据。
private func inkBounds(_ rep: NSBitmapImageRep) -> CGRect {
    let w = rep.pixelsWide, h = rep.pixelsHigh
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h {
        for x in 0..<w {
            guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.1 else { continue }
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
    guard maxX >= minX, maxY >= minY else { return .zero }
    // 钳到画布内：cropping(to:) 的矩形越界会返回 nil（SVG 撑满整高时正好触到边界）
    let x0 = max(0, min(minX, w - 1))
    let y0 = max(0, min(minY, h - 1))
    let x1 = max(x0, min(maxX, w - 1))
    let y1 = max(y0, min(maxY, h - 1))
    return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
}

// MARK: - 应用逻辑：状态栏 + 2 秒定时刷新 + Top10 进程流量菜单

// MARK: - VPN 状态探测（联动本机 mihomo 内核）

/// 只读探测，不改动 VPN 任何状态；在后台线程调用，不阻塞菜单刷新。
///
/// 判定规则（与 `vpn status` 一致的口径）：
/// 1. 内核控制 API（127.0.0.1:9090）不可达：
///    - 还有 mihomo 进程 → `.failed`（红了，内核在跑但接口死了）
///    - 没有 mihomo 进程 → `.off`（灰，没开 VPN）
/// 2. API 可达 → 经本地代理端口（127.0.0.1:7890）做一次连通性探测：
///    - 返回 204 → `.running`（绿）
///    - 否则 → `.failed`（红，内核在跑但出不去）
enum VpnProbe {
    private static let apiHost = "127.0.0.1"
    private static let apiPort: Int32 = 9090
    private static let proxyHost = "127.0.0.1"
    static let proxyPort = 7890
    static let mihomoPath = "/Library/PrivilegedHelperTools/mihomo"

    /// checkExternal=false 时只查本地 9090 控制接口（快且零外网流量），供菜单关闭时使用。
    static func detect(checkExternal: Bool) -> VpnStatus {
        let apiReq = "GET /version HTTP/1.1\r\nHost: 127.0.0.1:9090\r\nConnection: close\r\n\r\n"
        guard statusCode(host: apiHost, port: apiPort, request: apiReq, timeout: 0.8) == 200 else {
            return coreProcessRunning() ? .failed : .off
        }
        guard checkExternal else { return .running }
        // 直接经本地 HTTP 代理请求明文 generate_204，无需建 TLS，也不依赖 URLSession/CFNetwork 缓存。
        let probeReq = "GET http://www.gstatic.com/generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nConnection: close\r\n\r\n"
        let code = statusCode(host: proxyHost, port: Int32(proxyPort), request: probeReq, timeout: 4)
        return code == 204 ? .running : .failed
    }

    /// 原生 BSD socket 轻量 HTTP 探测：非阻塞 connect + poll 超时，无需 URLSession 或 TLS 会话缓存。
    private static func statusCode(host: String, port: Int32, request: String, timeout: TimeInterval) -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }

        let cr = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let timeoutMs = Int32(max(1, min(Double(Int32.max), timeout * 1000)))
        if cr != 0 {
            guard errno == EINPROGRESS else { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, timeoutMs) == 1 else { return nil }
            var soerr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &len) == 0, soerr == 0 else { return nil }
        }

        _ = fcntl(fd, F_SETFL, flags)
        let tv = timeval(tv_sec: Int(timeout),
                         tv_usec: Int32((timeout.truncatingRemainder(dividingBy: 1)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, [tv], socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, [tv], socklen_t(MemoryLayout<timeval>.size))

        let bytes = Array(request.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { ptr -> Int in
                send(fd, ptr.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
            }
            if n <= 0 { return nil }
            sent += n
        }

        var buf = [UInt8](repeating: 0, count: 64)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0, let text = String(bytes: buf[0..<n], encoding: .isoLatin1) else { return nil }
        let parts = text.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        return Int(parts[1])
    }

    /// mihomo 内核进程是否在跑：直接在内核进程表里按可执行路径匹配，免去 fork pgrep 的开销。
    private static func coreProcessRunning() -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return false }
        let strideSize = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / strideSize + 16)
        var byteCount = procs.count * strideSize
        guard sysctl(&mib, 4, &procs, &byteCount, nil, 0) == 0 else { return false }
        let count = byteCount / strideSize
        let pathCapacity = 4096
        var pathBuffer = [CChar](repeating: 0, count: pathCapacity)
        for i in 0..<count {
            let pid = procs[i].kp_proc.p_pid
            guard pid > 0 else { continue }
            let len = proc_pidpath(Int32(pid), &pathBuffer, UInt32(pathCapacity))
            guard len > 0 else { continue }
            if String(cString: pathBuffer) == mihomoPath { return true }
        }
        return false
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let refreshInterval: TimeInterval = 2
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var lastSample: (rx: Int64, tx: Int64)?

    // 功耗：SMC PSTR（系统运行）/ PDTR（电源输入）+ 电池充电功率，2 秒采样 + EMA 平滑
    private let powerSampler = PowerSampler()
    private var systemPowerW: Double = 0
    private var adapterPowerW: Double = 0
    private var batteryPowerW: Double = 0
    private var systemPowerHasSample = false
    private var adapterPowerHasSample = false
    private var batteryPowerHasSample = false
    private let powerSmoothingFactor = 0.3
    // 芯片图标：语义是「整机」，且与项目 logo（闪电）区分开
    private let systemPowerIconName: String = {
        for name in ["cpu.fill", "cpu", "memorychip.fill"] {
            if NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil { return name }
        }
        return "cpu"
    }()
    private let adapterPowerIconName: String = {
        for name in ["powerplug.fill", "powerplug"] {
            if NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil { return name }
        }
        return "bolt.fill"
    }()
    private let batteryPowerIconName: String = {
        // 实心电池块 + 闪电（无内边框），与 bolt.fill / powerplug.fill 的实心风格一致
        for name in ["bolt.batteryblock.fill", "battery.100.bolt", "battery.100"] {
            if NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil { return name }
        }
        return "battery.100"
    }()
    // 底部功能项图标：与功耗行同为面性填充风格；旧系统回退到填充柱状图/原线框符号。

    // 进程流量：nettop 的 bytes 是进程启动以来的累计值，本地存上一次快照做差求速度
    private var procLast: [String: (inBytes: Int64, outBytes: Int64)] = [:]
    private var topProcesses: [ProcSpeed] = []
    private var isSamplingProcs = false
    private var lastProcSampleAt = Date()

    private var isMenuOpen = false          // 菜单是否处于打开状态（打开期间才需要实时重填）
    private var lastMenuSignature = ""      // 上次渲染的 Top10 内容签名：数据没变就不重填，避免闪烁
    private var lastRenderedSpeed: (up: String, down: String)?

    // VPN 状态：标题行小圆点。后台探测，不阻塞主线程
    private var vpnStatus: VpnStatus = .off
    private var isProbingVpn = false
    private var isTogglingVpn = false
    private var vpnPollCounter = 0
    // 进程名列宽：菜单【打开瞬间】按当时最宽进程名测一次并钉住，打开期间所有重填沿用它，
    // 之后 Top10 数据再怎么变，菜单宽度都恒定（速度列本就按最坏情况恒定预留）。
    private var pinnedNameW: CGFloat = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
        // 状态栏按钮对 image 有系统默认的横向内容边距（非我们渲染图 padding）。
        // 通过 NSImage.alignmentRectInsets 声明「对齐矩形=整个图」，消除按钮额外边距，
        // 让图标两侧贴近（配合 horizontalPad=0 后剩余空间来自此边距）。
        render(up: "0KB/s", down: "0KB/s")
        setupMenu()   // 菜单只创建一次；打开期间由数据更新直接重填，与状态栏同步刷新

        lastSample = currentBytes()
        refresh()   // 立即跑第一轮：状态栏 + 进程快照基线

        let timer = Timer.scheduledTimer(withTimeInterval: refreshInterval,
                                         repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // 只在菜单打开期间临时防 App Nap，保证 Top10 按 2 秒刷新；菜单关闭后立刻释放，
    // 让系统在锁屏 / 屏幕休眠 / 用户长期未交互时自动接管 App Nap 降频节能。
    private var menuActivityToken: NSObjectProtocol?

    /// 退出时显式释放活动令牌，与 beginActivity 成对。
    func applicationWillTerminate(_ notification: Notification) {
        powerSampler.close()
        if let token = menuActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            menuActivityToken = nil
        }
    }

    // MARK: 菜单

    /// 菜单只创建一次并常驻 statusItem。旧实现每次数据更新都新建 NSMenu 赋给 statusItem，
    /// 但屏幕上「已打开的那个菜单」仍是旧对象，新赋值对它无效，
    /// 且 menuNeedsUpdate 只在打开瞬间触发一次 → 菜单开着时 Top10 永远不刷新。
    /// 现改为：打开期间直接重填同一个菜单实例，与状态栏同步 2 秒刷新。
    private func setupMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        fillRows(into: menu, nameW: pinnedNameW)
        statusItem.menu = menu
    }

    /// 菜单 delegate：打开瞬间强制重填一次，保证展示的就是最新排名。
    /// 同时在这里重新测定并「钉住」进程名列宽——打开之后的定时重填全部沿用该值，
    /// 菜单宽度在整段打开期间保持恒定。
    func menuNeedsUpdate(_ menu: NSMenu) {
        // 菜单关闭期间不读 SMC/电池；打开瞬间先刷新一次，让首屏就是当前值。
        refreshPower()
        lastMenuSignature = currentMenuSignature()
        var nameW: CGFloat = 0
        for p in topProcesses { nameW = max(nameW, measuredWidth(p.name)) }
        pinnedNameW = min(nameW, menuNameMaxW)
        menu.removeAllItems()
        fillRows(into: menu, nameW: pinnedNameW)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        if menuActivityToken == nil {
            menuActivityToken = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "NetSpeed 菜单实时刷新")
        }
        // 菜单关闭期间进程采样暂停：重开时清空旧快照，第一轮只建基线（速率自然为 0），
        // 与下一次差分之间的间隔就是真实间隔，不会把关闭期间的累计流量算成尖峰。
        procLast.removeAll(keepingCapacity: true)
        sampleProcesses()
        probeVpn(checkExternal: true)   // 打开瞬间再做完整探测，尽量不让圆点显示旧状态
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        if let token = menuActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            menuActivityToken = nil
        }
    }

    private func currentMenuSignature() -> String {
        topProcesses
            .map { "\($0.name)|\(formatSpeed($0.down))|\(formatSpeed($0.up))" }
            .joined(separator: "\n")
            + "\nPWR|\(formatWatts(systemPowerW))|\(formatWatts(adapterPowerW))|\(formatWatts(batteryPowerW))"
            + "\nVPN|\(vpnStatus.rawValue)"
    }

    /// 菜单打开中 → 直接重填当前打开的菜单，Top10 与状态栏同步实时刷新。
    /// 内容签名没变化时跳过，避免空闲时每 2 秒无意义重绘（高亮/闪烁）。
    private func refillOpenMenu() {
        guard isMenuOpen, let menu = statusItem.menu else { return }
        let signature = currentMenuSignature()
        guard signature != lastMenuSignature else { return }
        lastMenuSignature = signature

        // 进程行数未变时原地更新文字，避免每 2 秒销毁并重建全部 15 个菜单项、
        // 重新分配 NSMenuItem / NSView / NSAttributedString。行数变化才走全量重填。
        let expectedCount = 3 + topProcesses.count + 3
        if menu.items.count == expectedCount, let header = menu.items.first?.view as? MenuHeaderView {
            header.updateVpnStatus(vpnStatus)
            for (index, p) in topProcesses.enumerated() {
                menu.items[2 + index].attributedTitle = Self.rowTitle(
                    p.name,
                    formatSpeed(p.down) + "↓",
                    formatSpeed(p.up) + "↑",
                    nameW: pinnedNameW)
            }
            let powerValues = [formatWatts(systemPowerW), formatWatts(adapterPowerW), formatWatts(batteryPowerW)]
            for (offset, label) in ["系统运行功耗", "电源输入功率", "电池充电功率"].enumerated() {
                menu.items[3 + topProcesses.count + offset].attributedTitle =
                    Self.powerTitle(label, powerValues[offset], nameW: pinnedNameW)
            }
            return
        }
        menu.removeAllItems()
        fillRows(into: menu, nameW: pinnedNameW)   // 沿用打开瞬间钉住的列宽，宽度不变
    }

    private static func rowTitle(_ name: String, _ down: String, _ up: String, nameW: CGFloat) -> NSAttributedString {
        let text = "\(truncateToWidth(name, targetWidth: nameW))\t\(down)\t\(up)"
        return NSAttributedString(string: text, attributes: [
            .font: menuFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: menuRowStyle(nameW: nameW),
        ])
    }

    private static func powerTitle(_ label: String, _ value: String, nameW: CGFloat) -> NSAttributedString {
        let text = "\(label)\t\t\(value)"
        let attr = NSMutableAttributedString(string: text, attributes: [
            .font: menuFooterFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: menuRowStyle(nameW: nameW),
        ])
        let valueRange = NSRange(location: (label as NSString).length + 2, length: (value as NSString).length)
        attr.addAttribute(.font, value: menuFont, range: valueRange)
        return attr
    }

    /// - Parameter nameW: 进程名列宽。由 menuNeedsUpdate 在打开瞬间钉住
    ///   （min(最宽进程名, menuNameMaxW)），打开期间的定时重填沿用它 → 列宽恒定。
    ///   速度两列恒用 menuSpeedFieldW（最坏情况预留），列间距恒用 menuGapW。
    private func fillRows(into menu: NSMenu, nameW: CGFloat) {
        // 无表头——用速度值后缀箭头区分：下载列加 ↓、上传列加 ↑（方向与状态栏一致）。
        // 三列由制表位定位：进程名左对齐，两个速度列右对齐。
        let downArrow = "↓", upArrow = "↑"

        /// 标题行（NetSpeed + 关闭按钮）。宽度 = 内容区 + 两侧内边距，
        /// 与菜单宽度一致，按钮因此贴在最右缘。
        func headerItem(width: CGFloat) -> NSMenuItem {
            let view = MenuHeaderView(contentWidth: width,
                                      vpnStatus: vpnStatus,
                                      onClose: { NSApp.terminate(nil) },
                                      onToggleVpn: { [weak self] in self?.toggleVpn() })
            let it = NSMenuItem()
            it.view = view
            it.isEnabled = false
            return it
        }

        // 进程行：原生菜单项 + 透明占位图标（标题列左缘由系统统一决定）。
        // 点击任意进程行 → 打开活动监视器的「网络」页。
        func processItem(_ name: String, _ down: String, _ up: String) -> NSMenuItem {
            let it = NSMenuItem()
            it.attributedTitle = Self.rowTitle(name, down, up, nameW: nameW)
            it.image = menuInvisibleIcon
            it.action = #selector(openActivityMonitorNetwork)
            it.target = self
            it.isEnabled = true
            return it
        }

        // 功耗行：图标 = 左侧 SF Symbol（原生图标列），标题 = 「标签 \t 数值」，
        // 数值走与速度列相同的右对齐制表位 → 右缘与表格右缘严格对齐。
        // 数值与进程行同一字体（SF Mono 11pt），走同一个右对齐制表位 → 与第 3 列严格对齐。
        func powerItem(iconName: String, label: String, value: String) -> NSMenuItem {
            let it = NSMenuItem()
            it.attributedTitle = Self.powerTitle(label, value, nameW: nameW)
            it.image = cachedMenuSymbolImage(iconName, inkSize: menuPowerIconInkSize)
            it.action = #selector(openActivityMonitorEnergy)   // 点击任意功耗行 → 活动监视器「能耗」页
            it.target = self
            it.isEnabled = true
            return it
        }

        // 顶部标题行：NetSpeed（大一号、加粗）+ 最右侧关闭按钮。
        // 视图项宽度决定菜单宽度，因此先按行内容算好整宽再构造，按钮才能贴到最右缘。
        menu.addItem(headerItem(width: menuContentWidth(nameW: nameW)))
        menu.addItem(.separator())      // 标题行与进程列表之间的分隔线

        for p in topProcesses {
            menu.addItem(processItem(p.name,
                                     formatSpeed(p.down) + downArrow,
                                     formatSpeed(p.up) + upArrow))
        }

        menu.addItem(.separator())

        menu.addItem(powerItem(iconName: systemPowerIconName,
                               label: "系统运行功耗",
                               value: formatWatts(systemPowerW)))
        menu.addItem(powerItem(iconName: adapterPowerIconName,
                               label: "电源输入功率",
                               value: formatWatts(adapterPowerW)))
        menu.addItem(powerItem(iconName: batteryPowerIconName,
                               label: "电池充电功率",
                               value: formatWatts(batteryPowerW)))
    }

    /// 打开活动监视器并落到指定标签页（0=CPU 1=内存 2=能耗 3=磁盘 4=网络）。
    ///
    /// 活动监视器只在【启动时】读取 `SelectedTab` 偏好，且没有可用的命令行参数切换标签页
    /// （`strings` 里只有一个 `-file`），运行中改偏好或传参都不会切页。
    /// 因此这里的策略是：未运行 → 先写偏好再启动，保证落在目标页；
    /// 已运行 → 只把它激活到前台，不改动用户当前的标签页与窗口状态。
    private func openActivityMonitor(tab: Int) {
        let bundleID = "com.apple.ActivityMonitor"
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            running.activate(options: [.activateAllWindows])
            return
        }
        let defaults = UserDefaults(suiteName: bundleID)
        defaults?.set(tab, forKey: "SelectedTab")
        defaults?.synchronize()
        NSWorkspace.shared.open(URL(fileURLWithPath: activityMonitorPath))
    }

    @objc private func openActivityMonitorNetwork() { openActivityMonitor(tab: 4) }
    @objc private func openActivityMonitorEnergy() { openActivityMonitor(tab: 2) }

    // MARK: 定时刷新

    private func render(up: String, down: String) {
        if let last = lastRenderedSpeed, last.up == up, last.down == down { return }
        lastRenderedSpeed = (up, down)
        let img = StatusRenderer.image(up: up, down: down)
        statusItem.button?.image = img
        // 显式设 statusItem.length = 图片宽 → 消除系统给图片加的约16pt默认横向padding，
        // 按钮宽度与图片一致，左右只保留图片内 horizontalPad 的留白（各4pt）。文字变化时宽度恒定。
        statusItem.length = img.size.width
        statusItem.button?.imageScaling = .scaleProportionallyUpOrDown
    }

    private func refresh() {
        // 状态栏总网速
        let sample = currentBytes()
        if let prev = lastSample {
            let upSpeed = Double(wrapDelta32(sample.tx, prev.tx)) / refreshInterval
            let downSpeed = Double(wrapDelta32(sample.rx, prev.rx)) / refreshInterval
            render(up: formatSpeed(upSpeed), down: formatSpeed(downSpeed))
        }
        lastSample = sample

        if isMenuOpen {
            // 菜单可见时才需要进程 Top10、功耗与完整 VPN 连通性。
            refreshPower()
            sampleProcesses()
            probeVpn(checkExternal: true)
        } else {
            // 关闭时零子进程、零 SMC、零外网：只每 10 秒查一次本地控制接口，
            // 让下次打开菜单时圆点不至于太旧；打开瞬间仍会完整重探。
            vpnPollCounter += 1
            if vpnPollCounter >= 5 {
                vpnPollCounter = 0
                probeVpn(checkExternal: false)
            }
        }
    }

    // MARK: VPN 状态

    /// 点击 VPN 胶囊：按当前状态切换（关 → 开，开 → 关，失败 → 重启）。
    private func toggleVpn() {
        guard !isTogglingVpn else { return }
        let action: String
        switch vpnStatus {
        case .off:     action = "on"
        case .running: action = "off"
        case .failed:  action = "restart"
        }
        isTogglingVpn = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            Self.runVpnCLI(action)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isTogglingVpn = false
                self.probeVpn(checkExternal: self.isMenuOpen)   // 立即重探一次，圆点马上反映新状态
            }
        }
    }

    /// 调用本地 vpn 脚本（~/.local/bin/vpn）切换内核与系统代理。
    /// 脚本内部走 sudo -n /usr/local/bin/clash-root（sudoers 已 NOPASSWD），无需密码。
    private static func runVpnCLI(_ action: String) {
        let script = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/vpn").path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["-c", "exec \"\(script)\" \(action)"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return }
        task.waitUntilExit()
    }

    private func probeVpn(checkExternal: Bool) {
        guard !isProbingVpn else { return }
        isProbingVpn = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = VpnProbe.detect(checkExternal: checkExternal)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProbingVpn = false
                // 只查本地接口时无法判断外网连通性失败；保留已有的红色，等打开菜单后完整重探。
                let resolved = (!checkExternal && status == .running && self.vpnStatus == .failed)
                    ? self.vpnStatus : status
                guard resolved != self.vpnStatus else { return }
                self.vpnStatus = resolved
                self.refillOpenMenu()   // 状态变了才重填（签名含 VPN 状态），避免闪烁
            }
        }
    }

    // MARK: 功耗采样

    private func refreshPower() {
        applyPowerSample(powerSampler.systemPowerWatts(),
                         into: &systemPowerW, hasSample: &systemPowerHasSample)
        applyPowerSample(powerSampler.adapterPowerWatts(),
                         into: &adapterPowerW, hasSample: &adapterPowerHasSample)
        applyPowerSample(batteryChargingWatts(),
                         into: &batteryPowerW, hasSample: &batteryPowerHasSample)
    }

    /// EMA 平滑；读不到时立即回落到 0W（PDTR 在电池供电时也是 0）。
    private func applyPowerSample(_ raw: Double?,
                                  into value: inout Double,
                                  hasSample: inout Bool) {
        guard let raw else {
            value = 0
            hasSample = false
            return
        }
        let clamped = min(max(raw, 0), 999.9)
        if !hasSample || clamped <= 0.05 {
            value = clamped
            hasSample = true
            return
        }
        value += (clamped - value) * powerSmoothingFactor
    }

    // MARK: nettop 采样

    private func sampleProcesses() {
        guard !isSamplingProcs else { return }
        isSamplingProcs = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let rows = Self.runNettop()
            // 菜单处于 tracking（模态跟踪）模式时，DispatchQueue.main.async 会被排到菜单关闭后才执行；
            // 用 common 模式的 RunLoop block 保证菜单打开期间也能实时刷新 Top10。
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                guard let self else { return }
                self.applyProcessSample(rows)
                self.isSamplingProcs = false
            }
        }
    }

    /// 运行 nettop，解析出 [进程key: (累计入, 累计出)]
    private static func runNettop() -> [(key: String, inBytes: Int64, outBytes: Int64)] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        // -P 按进程聚合 -L 1 单次输出 -x 原始数值 -n 不做域名解析
        task.arguments = ["-P", "-L", "1", "-x", "-n"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return [] }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return [] }

        var result: [(String, Int64, Int64)] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 6, f[0] != "time" else { continue }   // 跳过表头
            // f[1]="进程名.pid"，f[4]=bytes_in，f[5]=bytes_out（-x 下均为累计原始值）
            let key = String(f[1]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let inB = Int64(f[4]) ?? 0
            let outB = Int64(f[5]) ?? 0
            result.append((key, inB, outB))
        }
        return result
    }

    private func applyProcessSample(_ rows: [(key: String, inBytes: Int64, outBytes: Int64)]) {
        // 用两次采样间的真实时间差（而非 nettop 运行耗时）算速度
        let now = Date()
        let dt = max(0.5, now.timeIntervalSince(lastProcSampleAt))
        lastProcSampleAt = now

        var speeds: [ProcSpeed] = []
        for row in rows {
            let prev = procLast[row.key]
            // 注意：nettop 的进程累计值是真 64 位（会超 2³²）但【不单调】——
            // 连接关闭时其字节会从统计中消失（实测 sharingd 传输中会回退数百 MB）。
            // 所以这里必须钳位为 0，不能用 wrapDelta32（会把回退误算成巨大正尖峰）。
            let dIn = max(0, row.inBytes - (prev?.inBytes ?? row.inBytes))
            let dOut = max(0, row.outBytes - (prev?.outBytes ?? row.outBytes))
            procLast[row.key] = (row.inBytes, row.outBytes)

            let name = procDisplayName(row.key)
            if let idx = speeds.firstIndex(where: { $0.name == name }) {
                speeds[idx] = ProcSpeed(name: name,
                                        down: speeds[idx].down + Double(dIn) / dt,
                                        up: speeds[idx].up + Double(dOut) / dt)
            } else {
                speeds.append(ProcSpeed(name: name,
                                        down: Double(dIn) / dt,
                                        up: Double(dOut) / dt))
            }
        }
        // 清理已退出进程的旧快照，防止字典无限增长
        let alive = Set(rows.map(\.key))
        procLast = procLast.filter { alive.contains($0.key) }

        let wasEmpty = topProcesses.isEmpty
        topProcesses = Array(speeds.sorted { $0.total > $1.total }.prefix(10))
        // 首次基线（速率为 0 的那轮）返回后，按真实进程名重钉列宽再展示；
        // 从第二次起 refillOpenMenu 只增量更新文字，宽度保持不动。
        if wasEmpty, !topProcesses.isEmpty, let menu = statusItem.menu {
            var nameW: CGFloat = 0
            for p in topProcesses { nameW = max(nameW, measuredWidth(p.name)) }
            pinnedNameW = min(nameW, menuNameMaxW)
            menu.removeAllItems()
            fillRows(into: menu, nameW: pinnedNameW)
            lastMenuSignature = currentMenuSignature()
            return
        }
        refillOpenMenu()   // 菜单打开中：直接重填当前菜单 → 与状态栏同步实时刷新
    }

    /// 弹出真实菜单（--show-menu），供截图核对系统实际排版。
    func showMenuForScreenshot() {
        guard let menu = statusItem.menu, let button = statusItem.button else { return }
        menuNeedsUpdate(menu)
        isMenuOpen = true
        // 与真实点击一致：从按钮下沿向下弹出（按钮坐标系 y 向上，故取负值）
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: -4),
                   in: button)
    }

    /// "python3.11.1727" → "python3.11"（去最后的 .pid）；同进程多连接 nettop 已按 pid 聚合
    private func procDisplayName(_ key: String) -> String {
        guard let lastDot = key.lastIndex(of: "."),
              key[key.index(after: lastDot)...].allSatisfy(\.isNumber) else {
            return key
        }
        return String(key[..<lastDot]).trimmingCharacters(in: .whitespaces)
    }
}

// 调试模式：--debug-power 连续打印 5 次 PSTR/PDTR 与电池充电功率后退出。
if CommandLine.arguments.contains("--debug-power") {
    let sampler = PowerSampler()
    for i in 0..<5 {
        let pstr = sampler.systemPowerWatts()
        let pdtr = sampler.adapterPowerWatts()
        let battery = batteryChargingWatts()
        print("PSTR=\(pstr.map { String(format: "%.2f", $0) } ?? "nil") "
            + "PDTR=\(pdtr.map { String(format: "%.2f", $0) } ?? "nil") "
            + "BATT=\(battery.map { String(format: "%.2f", $0) } ?? "nil")")
        if i < 4 { Thread.sleep(forTimeInterval: 1) }
    }
    sampler.close()
    exit(0)
}

// 调试模式：--debug-bytes 打印一次累计收发字节数后退出。
// 用于校验接口统计口径：与 netstat -ib 中 en* + awdl0（按接口去重）的合计对账。
if CommandLine.arguments.contains("--debug-bytes") {
    let b = currentBytes()
    print("rx=\(b.rx) tx=\(b.tx)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // 不出现在 Dock，纯状态栏应用

// 调试模式：--show-menu 直接弹出真实菜单并保持打开，供截图核对系统实际渲染效果。
if CommandLine.arguments.contains("--show-menu") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        delegate.showMenuForScreenshot()
    }
}
app.run()

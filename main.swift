import AppKit
import IOKit
import ServiceManagement

// MARK: - Readings

let hostPort = mach_host_self()

struct CPUTicks { var user: UInt32 = 0, system: UInt32 = 0, idle: UInt32 = 0 }

func cpuTicks() -> CPUTicks {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return CPUTicks() }
    let t = info.cpu_ticks // user, system, idle, nice
    return CPUTicks(user: t.0 &+ t.3, system: t.1, idle: t.2)
}

struct Memory {
    var app = 0.0, wired = 0.0, compressed = 0.0, swap = 0.0
    var total = Double(ProcessInfo.processInfo.physicalMemory)
    var pressure: Int32 = 1 // 1 normal, 2 warning, 4 critical
    var used: Double { app + wired + compressed }
}

func memory() -> Memory {
    var m = Memory()
    var s = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &s) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
        }
    }
    if kr == KERN_SUCCESS {
        // Same breakdown as Activity Monitor: Memory Used = App + Wired + Compressed.
        let page = Double(vm_kernel_page_size)
        m.app = Double(max(Int64(s.internal_page_count) - Int64(s.purgeable_count), 0)) * page
        m.wired = Double(s.wire_count) * page
        m.compressed = Double(s.compressor_page_count) * page
    }
    var swap = xsw_usage(), size = MemoryLayout<xsw_usage>.size
    if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 { m.swap = Double(swap.xsu_used) }
    size = MemoryLayout<Int32>.size
    sysctlbyname("kern.memorystatus_vm_pressure_level", &m.pressure, &size, nil, 0)
    return m
}

/// Byte counters of physical interfaces (Wi-Fi, Ethernet, cellular); VPN tunnels are skipped
/// so their traffic is not counted twice. The counters are 32-bit and wrap.
func interfaceCounters() -> [String: (rx: UInt32, tx: UInt32)] {
    var result: [String: (rx: UInt32, tx: UInt32)] = [:]
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0 else { return result }
    defer { freeifaddrs(ifap) }
    var p = ifap
    while let ifa = p?.pointee {
        p = ifa.ifa_next
        let name = String(cString: ifa.ifa_name)
        guard name.hasPrefix("en") || name.hasPrefix("pdp_ip"),
              ifa.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
              let data = ifa.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
        result[name] = (data.pointee.ifi_ibytes, data.pointee.ifi_obytes)
    }
    return result
}

func diskCounters() -> (read: UInt64, write: UInt64) {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iter) == KERN_SUCCESS
    else { return (0, 0) }
    defer { IOObjectRelease(iter) }
    var read: UInt64 = 0, write: UInt64 = 0
    var service = IOIteratorNext(iter)
    while service != 0 {
        if let stats = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] {
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            write += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        IOObjectRelease(service)
        service = IOIteratorNext(iter)
    }
    return (read, write)
}

/// GPU busy fraction and memory in use, from the accelerator's performance statistics.
func gpu() -> (usage: Double, memory: Double) {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS
    else { return (0, 0) }
    defer { IOObjectRelease(iter) }
    var usage = 0.0, memory = 0.0
    var service = IOIteratorNext(iter)
    while service != 0 {
        if let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] {
            usage = max(usage, ((stats["Device Utilization %"] as? NSNumber)?.doubleValue ?? 0) / 100)
            memory += (stats["In use system memory"] as? NSNumber)?.doubleValue ?? 0
        }
        IOObjectRelease(service)
        service = IOIteratorNext(iter)
    }
    return (usage, memory)
}

func diskSpace() -> (free: Double, total: Double) {
    let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
    let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys)
    return (Double(v?.volumeAvailableCapacityForImportantUsage ?? 0), Double(v?.volumeTotalCapacity ?? 0))
}

struct Proc { let name: String; let cpu: Double; let rss: Double }

func processes() -> [Proc] {
    let ps = Process()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-Aeo", "pcpu=,rss=,comm="]
    ps.environment = ["LC_ALL": "C"]
    let pipe = Pipe()
    ps.standardOutput = pipe
    guard (try? ps.run()) != nil else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    ps.waitUntilExit()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
        let f = line.split(separator: " ")
        guard f.count >= 3, let cpu = Double(f[0]), let rss = Double(f[1]) else { return nil }
        let path = f[2...].joined(separator: " ")
        return Proc(name: (path as NSString).lastPathComponent, cpu: cpu, rss: rss * 1024)
    }
}

// MARK: - Sampling

struct Snapshot {
    var user = 0.0, system = 0.0 // fraction of all cores
    var mem = Memory()
    var gpu = 0.0, gpuMemory = 0.0
    var netIn = 0.0, netOut = 0.0, diskRead = 0.0, diskWrite = 0.0 // bytes per second
    var cpu: Double { user + system }
}

final class Sampler {
    private var cpu = cpuTicks()
    private var net = interfaceCounters()
    private var disk = diskCounters()
    private var time = Date()

    func next() -> Snapshot {
        let now = Date(), dt = max(now.timeIntervalSince(time), 0.001)
        let c = cpuTicks(), n = interfaceCounters(), d = diskCounters()
        var s = Snapshot(mem: memory())
        (s.gpu, s.gpuMemory) = gpu()

        let user = Double(c.user &- cpu.user), system = Double(c.system &- cpu.system)
        let total = user + system + Double(c.idle &- cpu.idle)
        if total > 0 { s.user = user / total; s.system = system / total }
        for (name, cur) in n {
            guard let old = net[name] else { continue }
            s.netIn += Double(cur.rx &- old.rx) / dt
            s.netOut += Double(cur.tx &- old.tx) / dt
        }
        // A disk that is ejected makes the sum drop; report zero for that interval.
        s.diskRead = d.read >= disk.read ? Double(d.read - disk.read) / dt : 0
        s.diskWrite = d.write >= disk.write ? Double(d.write - disk.write) / dt : 0

        cpu = c; net = n; disk = d; time = now
        return s
    }
}

// MARK: - Formatting

func bytes(_ b: Double, short: Bool = false) -> String {
    let units = short ? ["B", "K", "M", "G", "T"] : ["B", "KB", "MB", "GB", "TB"]
    var v = b, i = 0
    while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
    let num = i == 0 || v >= 10 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    return short ? num + units[i] : "\(num) \(units[i])"
}

func percent(_ v: Double, decimals: Int = 0) -> String { String(format: "%.\(decimals)f%%", v * 100) }

func openActivityMonitor() {
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
                                       configuration: .init())
}

// MARK: - Dropdown panel

let headFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
let procFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
let captionFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)

/// Everything above the settings items, drawn as one view so the menu is exactly as wide
/// as its content. Clicking it opens Activity Monitor.
final class Dashboard: NSView {
    static let capacity = 60
    var snap = Snapshot()
    var cpuHistory: [(user: Double, system: Double)] = []
    var gpuHistory: [Double] = []
    var space = (free: 0.0, total: 0.0)
    var procs: [Proc] = []
    private let pad: CGFloat = 14

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 0))
        autoresizingMask = .width
        frame.size.height = layout(draw: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func record(_ s: Snapshot) {
        snap = s
        cpuHistory.append((s.user, s.system))
        gpuHistory.append(s.gpu)
        if cpuHistory.count > Self.capacity { cpuHistory.removeFirst(); gpuHistory.removeFirst() }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) { _ = layout(draw: true) }

    override func mouseUp(with event: NSEvent) {
        enclosingMenuItem?.menu?.cancelTracking()
        openActivityMonitor()
    }

    /// Lays out (and when `draw` is set, paints) the panel; returns its height.
    private func layout(draw: Bool) -> CGFloat {
        let s = snap, m = s.mem
        let width = bounds.width, inner = width - 2 * pad
        var y: CGFloat = 10

        func put(_ parts: [(String, NSColor)], _ font: NSFont, right: Bool = false) {
            guard draw else { return }
            let str = NSMutableAttributedString()
            for (t, c) in parts { str.append(NSAttributedString(string: t, attributes: [.font: font, .foregroundColor: c])) }
            str.draw(at: NSPoint(x: right ? width - pad - str.size().width : pad, y: y))
        }
        func heading(_ title: String, _ value: String) {
            put([(title, .labelColor)], headFont)
            put([(value, .labelColor)], headFont, right: true)
            y += 18
        }
        func detail(_ parts: [(String, NSColor)]) { put(parts, detailFont); y += 14 }
        func clipped(_ box: NSRect, radius: CGFloat, _ body: () -> Void) {
            let clip = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
            NSColor.quaternaryLabelColor.setFill()
            clip.fill()
            NSGraphicsContext.saveGraphicsState()
            clip.addClip()
            body()
            NSGraphicsContext.restoreGraphicsState()
        }
        // Area graphs, painted in order so later series sit on top.
        func graph(_ series: [([Double], NSColor)], height: CGFloat) {
            let box = NSRect(x: pad, y: y, width: inner, height: height)
            if draw {
                clipped(box, radius: 4) {
                    let step = box.width / CGFloat(Self.capacity - 1)
                    for (values, color) in series where values.count > 1 {
                        let x0 = box.maxX - CGFloat(values.count - 1) * step
                        let path = NSBezierPath()
                        path.move(to: NSPoint(x: x0, y: box.maxY))
                        for (i, v) in values.enumerated() {
                            path.line(to: NSPoint(x: x0 + CGFloat(i) * step, y: box.maxY - box.height * CGFloat(min(max(v, 0), 1))))
                        }
                        path.line(to: NSPoint(x: box.maxX, y: box.maxY))
                        path.close()
                        color.setFill()
                        path.fill()
                    }
                }
            }
            y += height + 5
        }
        // Horizontal stacked meter of fractions.
        func meter(_ parts: [(Double, NSColor)]) {
            let box = NSRect(x: pad, y: y, width: inner, height: 6)
            if draw {
                clipped(box, radius: 3) {
                    var x = box.minX
                    for (f, color) in parts {
                        let w = box.width * CGFloat(min(max(f, 0), 1))
                        color.setFill()
                        NSBezierPath(rect: NSRect(x: x, y: box.minY, width: w, height: box.height)).fill()
                        x += w
                    }
                }
            }
            y += 6 + 5
        }
        func separator() {
            y += 3
            if draw {
                NSColor.separatorColor.setFill()
                NSBezierPath(rect: NSRect(x: pad, y: y, width: inner, height: 1)).fill()
            }
            y += 9
        }

        let dim = NSColor.secondaryLabelColor
        heading("CPU", percent(s.cpu, decimals: 1))
        graph([(cpuHistory.map { $0.user + $0.system }, .systemBlue.withAlphaComponent(0.85)),
               (cpuHistory.map { $0.system }, .systemRed.withAlphaComponent(0.9))], height: 34)
        detail([("System ", .systemRed), (percent(s.system, decimals: 1) + "   ", dim),
                ("User ", .systemBlue), (percent(s.user, decimals: 1) + "   ", dim),
                ("Idle " + percent(1 - s.cpu, decimals: 1), dim)])
        y += 8

        heading("GPU", percent(s.gpu, decimals: 1))
        graph([(gpuHistory, .systemPurple.withAlphaComponent(0.85))], height: 24)
        detail([("Memory in use \(bytes(s.gpuMemory))", dim)])
        y += 8

        heading("RAM", "\(bytes(m.used)) of \(bytes(m.total))")
        meter([(m.app / m.total, .systemBlue), (m.wired / m.total, .systemOrange), (m.compressed / m.total, .systemYellow)])
        detail([("App ", .systemBlue), (bytes(m.app) + "   ", dim), ("Wired ", .systemOrange), (bytes(m.wired) + "   ", dim),
                ("Compressed ", .systemYellow), (bytes(m.compressed), dim)])
        let pressure: (String, NSColor) = switch m.pressure {
        case 4: ("Critical", .systemRed)
        case 2: ("Warning", .systemOrange)
        default: ("Normal", .systemGreen)
        }
        detail([("Swap \(bytes(m.swap))   Pressure ", dim), pressure])
        y += 8

        heading("Disk", "R \(bytes(s.diskRead))/s   W \(bytes(s.diskWrite))/s")
        meter([(space.total > 0 ? 1 - space.free / space.total : 0, .systemTeal)])
        detail([("\(bytes(space.free)) free of \(bytes(space.total))", dim)])
        y += 8

        heading("Network", "↓ \(bytes(s.netIn))/s   ↑ \(bytes(s.netOut))/s")
        separator()

        let colGap: CGFloat = 18, colWidth = (inner - colGap) / 2
        let byCPU = procs.sorted { $0.cpu > $1.cpu }.prefix(5).map { ($0.name, String(format: "%.1f%%", $0.cpu)) }
        let byMem = procs.sorted { $0.rss > $1.rss }.prefix(5).map { ($0.name, bytes($0.rss)) }
        if draw {
            let truncate = NSMutableParagraphStyle()
            truncate.lineBreakMode = .byTruncatingTail
            for (col, (title, rows)) in [("TOP CPU", byCPU), ("TOP MEMORY", byMem)].enumerated() {
                let x = pad + CGFloat(col) * (colWidth + colGap)
                var rowY = y
                NSAttributedString(string: title, attributes: [.font: captionFont, .foregroundColor: dim])
                    .draw(at: NSPoint(x: x, y: rowY))
                rowY += 15
                for (name, value) in rows {
                    let v = NSAttributedString(string: value, attributes: [.font: procFont, .foregroundColor: dim])
                    let vw = v.size().width
                    v.draw(at: NSPoint(x: x + colWidth - vw, y: rowY))
                    NSAttributedString(string: name, attributes: [.font: procFont, .foregroundColor: NSColor.labelColor,
                                                                  .paragraphStyle: truncate])
                        .draw(in: NSRect(x: x, y: rowY, width: colWidth - vw - 6, height: 16))
                    rowY += 16
                }
            }
        }
        y += 15 + 16 * 5 + 4
        return y
    }
}

// MARK: - Menu bar text

let barFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

/// Left-pads with figure spaces so the menu bar text keeps its width as numbers change.
func pad(_ s: String, _ width: Int) -> String { String(repeating: "\u{2007}", count: max(0, width - s.count)) + s }

func level(_ v: Double) -> NSColor? { v > 0.9 ? .systemRed : v > 0.7 ? .systemOrange : nil }

// MARK: - App

enum Metric: String, CaseIterable { case cpu = "CPU", gpu = "GPU", ram = "RAM", disk = "Disk", network = "Network" }

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let sampler = Sampler()
    let dashboard = Dashboard()
    var timer: Timer?
    var menuOpen = false

    let loginItem = NSMenuItem(title: "Launch at Login", action: nil, keyEquivalent: "")
    var barItems: [Metric: NSMenuItem] = [:]
    var intervalItems: [Double: NSMenuItem] = [:]

    let defaults = UserDefaults.standard
    var interval: Double { defaults.double(forKey: "interval") }
    func shows(_ m: Metric) -> Bool { defaults.bool(forKey: "bar.\(m.rawValue)") }

    func applicationDidFinishLaunching(_ note: Notification) {
        var initial: [String: Any] = ["interval": 2.0]
        for m in Metric.allCases { initial["bar.\(m.rawValue)"] = true }
        defaults.register(defaults: initial)
        buildMenu()
        tick()
        restartTimer()
    }

    func restartTimer() {
        timer?.invalidate()
        // .common mode keeps it ticking while the menu is open.
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func tick() {
        dashboard.record(sampler.next())
        updateBar()
        if menuOpen { refreshDetails() }
    }

    func updateBar() {
        let s = dashboard.snap
        let ramColor: NSColor? = s.mem.pressure >= 4 ? .systemRed : s.mem.pressure == 2 ? .systemOrange : nil
        var parts: [(String, NSColor?)] = []
        for m in Metric.allCases where shows(m) {
            switch m {
            case .cpu: parts.append(("CPU " + pad(percent(s.cpu), 3), level(s.cpu)))
            case .gpu: parts.append(("GPU " + pad(percent(s.gpu), 3), level(s.gpu)))
            case .ram: parts.append(("RAM " + pad(percent(s.mem.used / s.mem.total), 3), ramColor))
            case .disk: parts.append(("R " + pad(bytes(s.diskRead, short: true), 4) + " W " + pad(bytes(s.diskWrite, short: true), 4), nil))
            case .network: parts.append(("↓" + pad(bytes(s.netIn, short: true), 4) + " ↑" + pad(bytes(s.netOut, short: true), 4), nil))
            }
        }

        let button = statusItem.button!
        if parts.isEmpty {
            button.attributedTitle = NSAttributedString()
            button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: "Cockpit")
            return
        }
        button.image = nil
        let title = NSMutableAttributedString()
        for (i, (text, color)) in parts.enumerated() {
            var attrs: [NSAttributedString.Key: Any] = [.font: barFont]
            if let color { attrs[.foregroundColor] = color }
            title.append(NSAttributedString(string: (i > 0 ? "  " : "") + text, attributes: attrs))
        }
        button.attributedTitle = title
    }

    /// Disk space and the process list only matter while the menu is visible.
    func refreshDetails() {
        dashboard.space = diskSpace()
        DispatchQueue.global(qos: .utility).async {
            let procs = processes()
            DispatchQueue.main.async { [weak self] in
                self?.dashboard.procs = procs
                self?.dashboard.needsDisplay = true
            }
        }
    }

    func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        let panel = NSMenuItem()
        panel.view = dashboard
        menu.addItem(panel)
        menu.addItem(.separator())

        let bar = NSMenu()
        for m in Metric.allCases {
            let item = bar.addItem(withTitle: m.rawValue, action: #selector(toggleMetric(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = m.rawValue
            barItems[m] = item
        }
        menu.addItem(withTitle: "Show in Menu Bar", action: nil, keyEquivalent: "").submenu = bar

        let every = NSMenu()
        for secs in [1.0, 2.0, 5.0] {
            let item = every.addItem(withTitle: "\(Int(secs)) s", action: #selector(setInterval(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(secs)
            intervalItems[secs] = item
        }
        menu.addItem(withTitle: "Update Every", action: nil, keyEquivalent: "").submenu = every

        loginItem.target = self
        loginItem.action = #selector(toggleLogin)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open Activity Monitor", action: #selector(openMonitor), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Quit Cockpit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        refreshDetails()
        for (m, item) in barItems { item.state = shows(m) ? .on : .off }
        for (secs, item) in intervalItems { item.state = secs == interval ? .on : .off }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    @objc func toggleMetric(_ sender: NSMenuItem) {
        let key = "bar.\(sender.representedObject as! String)"
        defaults.set(!defaults.bool(forKey: key), forKey: key)
        updateBar()
    }

    @objc func setInterval(_ sender: NSMenuItem) {
        defaults.set(Double(sender.tag), forKey: "interval")
        restartTimer()
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func openMonitor() { openActivityMonitor() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()

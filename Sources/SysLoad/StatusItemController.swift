import AppKit
import SwiftUI
import Combine

/// Menu bar item: a cable icon over a Wi-Fi icon, gray when off, blue when the VPN goes over it, violet when a proxy does,
/// green when they go over the other, red when both are off; then a chip icon with "15%" (CPU) over a monitor icon
/// with "24%" (GPU), then "31/23W" (from the power adapter / the whole Mac; on battery just "23W")
/// over "50°" (hottest CPU die sensor), in two small lines, with Ollama (only while a model is loaded) and PyTorch
/// indicators before the numbers. Labels are short and icons stand for words: the menu bar has little width.
/// Everything else lives in the panel.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let model: AppModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var bag = Set<AnyCancellable>()

    init(model: AppModel) {
        self.model = model
        super.init()

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        if let button = item.button {
            button.target = self
            button.action = #selector(toggle)
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("SysLoad")
        }

        // A tick changes several properties at once: one redraw after all of them.
        model.objectWillChange
            .debounce(for: .milliseconds(10), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.render() }
            .store(in: &bag)
        render()
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.panelOpen = true
            let screen = button.window?.screen ?? NSScreen.main
            let height = min(PopoverView.fullHeight, (screen?.visibleFrame.height ?? PopoverView.fullHeight) - 20)
            let host = NSHostingController(rootView: PopoverView(height: height).environmentObject(model))
            // The size is set before the show instead: a size SwiftUI reports later, after the popover
            // is placed, leaves it off center or pushed up past the top of the screen.
            host.sizingOptions = []
            popover.contentViewController = host
            popover.contentSize = NSSize(width: PopoverView.width, height: height)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// A closed panel's SwiftUI views would still redraw their charts on every tick and hold their GPU textures,
    /// so they are built on open and dropped on close.
    func popoverDidClose(_ notification: Notification) {
        model.panelOpen = false
        popover.contentViewController = nil
    }

    private func render() {
        guard let button = item.button else { return }
        button.image = Self.image(cpu: model.cpu.total, gpu: model.gpu?.utilization, power: model.power,
                                  adapterPower: model.adapterPower, temperature: model.temps.cpuMax, network: model.network,
                                  ollama: model.ollamaState, torch: model.torchState)
        // No toolTip: on macOS 27.2 a status item's tooltip gets stuck after the pointer crosses the menu bar,
        // and every toolTip change moves it under the pointer, so text refreshed each tick dragged it across the screen.
    }

    static func image(cpu: Double, gpu: Double?, power: Double?, adapterPower: Double?, temperature: Double?, network: NetStatus,
                      ollama: OllamaState? = nil, torch: TorchState? = nil) -> NSImage {
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        let baselines: [CGFloat] = [12, 2]
        /// Draws `icon` centered on the text line at `baseline`, in a slot `width` wide starting at `x`.
        func drawIcon(_ icon: NSImage, x: CGFloat, width: CGFloat, baseline: CGFloat) {
            let center = baseline + valueFont.capHeight / 2
            icon.draw(in: NSRect(x: x + (width - icon.size.width) / 2, y: center - icon.size.height / 2,
                                 width: icon.size.width, height: icon.size.height))
        }

        // Network: a cable over Wi-Fi, colored by state.
        let netRows = [("cable.connector.horizontal", network.cable, "LAN"), ("wifi", network.wifi, "Wi-Fi")].map { name, link, label in
            symbol(name, color: Palette.link(link, vpn: network.secured), name: label, size: 9) ?? NSImage()
        }
        let netWidth = ceil(netRows.map(\.size.width).max() ?? 0)
        let glyphsLeft = netWidth + 8
        // Each column: its widest value, then a line per baseline as (label icon, text, load for color).
        // CPU is a chip, GPU a monitor (SF Symbols has no GPU icon); watts and degrees need no label, their units tell them apart.
        let columns: [(widest: String, rows: [(NSImage?, String, Double)])] = [
            ("100%", [(symbol("cpu", color: .secondaryLabelColor, name: "CPU", size: 8), Fmt.percent(cpu), cpu),
                      (symbol("display", color: .secondaryLabelColor, name: "GPU", size: 8), gpu.map(Fmt.percent) ?? "—", gpu ?? 0)]),
            // Colored by the Mac's own power. The column is wider only while an adapter is connected.
            (adapterPower == nil ? "100W" : "100/100W",
             [(nil, Fmt.power(adapter: adapterPower, mac: power, unit: "W", slash: "/"), Fmt.powerLoad(power)),
              (nil, Fmt.degrees(temperature), Fmt.heat(temperature))]),
        ]

        let glyphs = [ollama.flatMap(indicator), torch.flatMap(indicator)].compactMap { $0 }
        var right = glyphs.reduce(glyphsLeft - 6) { $0 + ceil($1.size.width) + 4 }
        let cells = columns.map { column in
            let labels = column.rows.map(\.0)
            let values = column.rows.map { NSAttributedString(string: $0.1, attributes: [.font: valueFont, .foregroundColor: Palette.barColor($0.2)]) }
            let left = right + 6
            let labelWidth = ceil(labels.compactMap { $0?.size.width }.max() ?? 0)
            // Fixed value width, right-aligned: the item doesn't jitter as numbers change.
            right = left + (labelWidth > 0 ? labelWidth + 3 : 0) + ceil((column.widest as NSString).size(withAttributes: [.font: valueFont]).width)
            return (left: left, labelWidth: labelWidth, right: right, labels: labels, values: values)
        }
        let width = right

        // draw(at:) takes the line's bottom-left corner; the baseline sits `descender` above it.
        let img = NSImage(size: NSSize(width: width, height: 22), flipped: false) { _ in
            for (i, baseline) in baselines.enumerated() { drawIcon(netRows[i], x: 0, width: netWidth, baseline: baseline) }
            var x = glyphsLeft
            for glyph in glyphs {
                glyph.draw(in: NSRect(origin: NSPoint(x: x, y: (22 - glyph.size.height) / 2), size: glyph.size))
                x += ceil(glyph.size.width) + 4
            }
            for cell in cells {
                for (i, baseline) in baselines.enumerated() {
                    if let label = cell.labels[i] { drawIcon(label, x: cell.left, width: cell.labelWidth, baseline: baseline) }
                    cell.values[i].draw(at: NSPoint(x: cell.right - cell.values[i].size().width, y: baseline + valueFont.descender))
                }
            }
            return true
        }
        img.isTemplate = false
        return img
    }

    /// None while Ollama runs with no model in memory, to save width; the panel still shows it.
    /// With models: green to red as they fill the GPU memory, filled while generating.
    private static func indicator(_ state: OllamaState) -> NSImage? {
        switch state {
        case .noModel: nil
        case .loaded(let memory, let busy): symbol(busy ? "brain.fill" : "brain", color: Palette.gradient(memory), name: "Ollama")
        }
    }

    /// A flame, like PyTorch's logo: green to red as its processes fill the GPU memory, filled while they compute.
    private static func indicator(_ state: TorchState) -> NSImage? {
        symbol(state.busy ? "flame.fill" : "flame", color: Palette.gradient(state.memory), name: "PyTorch")
    }

    private static func symbol(_ symbol: String, color: NSColor, name: String, size: CGFloat = 12) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: size < 12 ? .bold : .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: symbol, accessibilityDescription: name)?.withSymbolConfiguration(config)
    }
}

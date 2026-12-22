import AppKit
import SwiftUI
import UniformTypeIdentifiers
import KinesisCore

/// Which app the gestures below are for: everywhere, or one app that does some of them its own way.
struct AppScopeBar: View {
    @ObservedObject var model: BandModel
    @Binding var app: String?
    @Namespace private var bar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Wraps to a second line rather than scrolling out of sight.
        FlowRow(spacing: 6) {
            chip(nil, "everywhere", icon: nil)
            ForEach(model.appProfiles) { profile in
                chip(profile.bundleID, profile.name, icon: Self.icon(profile.bundleID))
            }
            AddAppMenu(model: model) { select($0) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("App")
    }

    private func chip(_ id: String?, _ title: String, icon: NSImage?) -> some View {
        let chosen = app == id
        return Button { select(id) } label: {
            HStack(spacing: 7) {
                if let icon {
                    Image(nsImage: icon).resizable().frame(width: 18, height: 18).saturation(chosen ? 1 : 0.55)
                } else {
                    Image(systemName: id == nil ? "macwindow.on.rectangle" : "app.dashed").font(.system(size: 11))
                }
                Text(title).font(KinesisType.label).lineLimit(1)
            }
            .foregroundStyle(chosen ? KinesisStyle.ink : KinesisStyle.secondary)
            .padding(.horizontal, 13).frame(height: 32)
            .background {
                PillSurface(fill: KinesisStyle.tray)
                if chosen { PillSurface(fill: KinesisStyle.chip, raised: true).matchedGeometryEffect(id: "scope", in: bar) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func select(_ id: String?) {
        withAnimation(reduceMotion ? nil : KinesisMotion.select) { app = id }
    }

    private static var icons: [String: NSImage] = [:]
    static func icon(_ bundleID: String) -> NSImage? {
        if let icon = icons[bundleID] { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons[bundleID] = icon
        return icon
    }
}

/// Offers the apps that are open now, and any other from disk.
private struct AddAppMenu: View {
    @ObservedObject var model: BandModel
    let added: (String) -> Void

    private struct OpenApp: Identifiable { let id: String; let name: String }
    private var openApps: [OpenApp] {
        var seen = Set(model.appProfiles.map(\.bundleID)).union([Bundle.main.bundleIdentifier ?? ""])
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, let name = app.localizedName,
                  seen.insert(id).inserted else { return nil }
            return OpenApp(id: id, name: name)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Menu {
            Section("open now") {
                ForEach(openApps) { app in Button(app.name) { add(app.id, app.name) } }
            }
            Button("choose another app…") { choose() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                Text("add app").font(KinesisType.label)
            }
            .foregroundStyle(KinesisStyle.secondary)
            .padding(.horizontal, 13).frame(height: 32)
            .overlay(Capsule().strokeBorder(KinesisStyle.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Add an app")
    }

    private func add(_ id: String, _ name: String) {
        model.addProfile(bundleID: id, name: name)
        added(id)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
        add(id, FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
    }
}

/// Lays its views in a row and starts another when one does not fit.
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var origin = CGPoint.zero, line: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if origin.x > 0, origin.x + size.width > width {
                origin = CGPoint(x: 0, y: origin.y + line + spacing)
                line = 0
            }
            defer { origin.x += size.width + spacing; line = max(line, size.height) }
            return CGRect(origin: origin, size: size)
        }
    }
}

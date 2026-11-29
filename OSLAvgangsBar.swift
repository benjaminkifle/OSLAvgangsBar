import SwiftUI
import Observation
import ServiceManagement

// Menu bar app showing live Oslo departures from Entur's open APIs.
let clientName = "oslavgangsbar-macos"

/// A route: one line from one platform.
struct Selection: Codable, Hashable {
    var stopName: String
    var quayId: String
    var platform: String?
    var lineId: String
    var lineCode: String
    var destination: String
    var mode: String
    var colour: String?

    static func load() -> Selection? {
        guard let data = UserDefaults.standard.data(forKey: "selection") else { return nil }
        return try? JSONDecoder().decode(Selection.self, from: data)
    }

    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "selection") }

    /// Identifies a route by platform and line.
    var key: String { quayId + "|" + lineId }

    var symbol: String {
        switch mode {
        case "bus", "coach": "bus.fill"
        case "metro": "tram.fill.tunnel"
        case "rail": "train.side.front.car"
        case "water": "ferry.fill"
        default: "tram.fill"
        }
    }
}

extension Color {
    init?(hex: String?) {
        guard let hex, let v = UInt32(hex, radix: 16) else { return nil }
        self.init(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

// MARK: - API

struct GraphQLResponse<T: Decodable>: Decodable { let data: T }

struct GraphQLRequest: Encodable { let query: String; let variables: [String: String] }

/// Sends a query to Entur's Journey Planner and decodes its `data`.
func graphQL<T: Decodable>(_ query: String, variables: [String: String], as _: T.Type) async throws -> T {
    var req = URLRequest(url: URL(string: "https://api.entur.io/journey-planner/v3/graphql")!)
    req.httpMethod = "POST"
    req.setValue(clientName, forHTTPHeaderField: "ET-Client-Name")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try JSONEncoder().encode(GraphQLRequest(query: query, variables: variables))
    let (data, _) = try await URLSession.shared.data(for: req)
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return try dec.decode(GraphQLResponse<T>.self, from: data).data
}

/// A disruption notice from Entur.
struct Situation: Decodable, Identifiable {
    struct Translated: Decodable { let value: String; let language: String? }
    let id: String
    let summary: [Translated]
    let description: [Translated]

    /// Prefers English, then Norwegian.
    private static func pick(_ texts: [Translated]) -> String? {
        (texts.first { $0.language == "en" } ?? texts.first { $0.language == "no" || $0.language == "nb" } ?? texts.first)?.value
    }
    var title: String { Self.pick(summary) ?? "Disruption" }
    var detail: String? { Self.pick(description).flatMap { $0 == title ? nil : $0 } }
}

struct Call: Decodable, Identifiable {
    let expectedDepartureTime: Date
    let realtime: Bool
    let cancellation: Bool
    let situations: [Situation]
    var id: Date { expectedDepartureTime }
    var minutes: Int { max(0, Int(expectedDepartureTime.timeIntervalSinceNow / 60)) }
    /// Time left, e.g. "now", "7 min", "9h 51m".
    var countdown: String {
        let m = minutes
        if m == 0 { return "now" }
        if m < 60 { return "\(m) min" }
        return m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m"
    }
}

struct QuayCalls: Decodable {
    struct Q: Decodable { let estimatedCalls: [Call] }
    let quay: Q
}

struct Stop: Decodable, Identifiable {
    let id: String
    let name: String
}

/// Stop places in Oslo county matching `text`.
func searchStops(_ text: String) async throws -> [Stop] {
    struct Collection: Decodable {
        struct Feature: Decodable {
            struct Props: Decodable {
                struct Names: Decodable { let display: String }
                let id: String
                let names: Names
            }
            let properties: Props
        }
        let features: [Feature]
    }
    var url = URLComponents(string: "https://api.entur.io/geocoder/v3/autocomplete")!
    url.queryItems = [
        .init(name: "q", value: text), .init(name: "layers", value: "stopPlace"),
        .init(name: "counties", value: "KVE:TopographicPlace:03"), .init(name: "limit", value: "8"),
    ]
    var req = URLRequest(url: url.url!)
    req.setValue(clientName, forHTTPHeaderField: "ET-Client-Name")
    let (data, _) = try await URLSession.shared.data(for: req)
    return try JSONDecoder().decode(Collection.self, from: data).features
        .map { Stop(id: $0.properties.id, name: $0.properties.names.display) }
}

/// The lines and platforms with upcoming departures from `stop`.
func lineOptions(at stop: Stop) async throws -> [Selection] {
    struct R: Decodable {
        struct SP: Decodable { let name: String; let quays: [Quay] }
        struct Quay: Decodable { let id: String; let publicCode: String?; let estimatedCalls: [C] }
        struct C: Decodable { let destinationDisplay: Dest; let serviceJourney: SJ }
        struct Dest: Decodable { let frontText: String }
        struct SJ: Decodable { let line: Line }
        struct Line: Decodable { let id: String; let publicCode: String; let transportMode: String; let presentation: P }
        struct P: Decodable { let colour: String? }
        let stopPlace: SP
    }
    let query = "query ($id: String!) { stopPlace(id: $id) { name quays { id publicCode estimatedCalls(numberOfDepartures: 40, numberOfDeparturesPerLineAndDestinationDisplay: 1) { destinationDisplay { frontText } serviceJourney { line { id publicCode transportMode presentation { colour } } } } } } }"
    let sp = try await graphQL(query, variables: ["id": stop.id], as: R.self).stopPlace
    var seen = Set<String>()
    return sp.quays.flatMap { q in
        q.estimatedCalls.compactMap { c in
            let l = c.serviceJourney.line
            guard seen.insert(q.id + l.id).inserted else { return nil }
            return Selection(stopName: sp.name, quayId: q.id, platform: q.publicCode, lineId: l.id,
                             lineCode: l.publicCode, destination: c.destinationDisplay.frontText,
                             mode: l.transportMode, colour: l.presentation.colour)
        }
    }
}

// MARK: - Model

@MainActor @Observable
final class Board {
    private(set) var selection: Selection? = Selection.load()
    private(set) var routes: [Selection] = {
        guard let data = UserDefaults.standard.data(forKey: "routes") else { return [] }
        return (try? JSONDecoder().decode([Selection].self, from: data)) ?? []
    }()
    var calls: [Call] = []
    var updated: Date?
    var error: String?

    init() {
        Task { while true { await refresh(); try? await Task.sleep(for: .seconds(30)) } }
    }

    var label: String {
        if error != nil && calls.isEmpty { return "?" }
        guard let next = calls.first(where: { !$0.cancellation }) else { return "–" }
        return next.countdown
    }

    /// The upcoming departures' notices, without duplicates.
    var notices: [Situation] {
        var seen = Set<String>()
        return calls.flatMap(\.situations).filter { seen.insert($0.id).inserted }
    }

    func select(_ s: Selection) {
        selection = s
        s.save()
        calls = []
        updated = nil
        Task { await refresh() }
    }

    func isSaved(_ s: Selection) -> Bool { routes.contains { $0.key == s.key } }

    func saveCurrentRoute() {
        guard let selection, !isSaved(selection) else { return }
        routes.append(selection)
        storeRoutes()
    }

    func removeRoute(_ s: Selection) {
        routes.removeAll { $0.key == s.key }
        storeRoutes()
    }

    private func storeRoutes() { UserDefaults.standard.set(try? JSONEncoder().encode(routes), forKey: "routes") }

    func refresh() async {
        guard let s = selection else { return }
        let query = "query ($quay: String!, $line: ID!) { quay(id: $quay) { estimatedCalls(numberOfDepartures: 6, whiteListed: {lines: [$line]}) { expectedDepartureTime realtime cancellation situations { id summary { value language } description { value language } } } } }"
        do {
            let result = try await graphQL(query, variables: ["quay": s.quayId, "line": s.lineId], as: QuayCalls.self)
                .quay.estimatedCalls
            guard s == selection else { return }  // the route changed during the request
            calls = result.filter { $0.expectedDepartureTime.timeIntervalSinceNow > -30 }
            updated = .now
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Views

struct LineBadge: View {
    let selection: Selection

    var body: some View {
        Text(selection.lineCode).font(.system(.headline, design: .rounded)).foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color(hex: selection.colour) ?? .gray, in: RoundedRectangle(cornerRadius: 5))
    }
}

/// A route row: mode icon, line badge, destination and subtitle.
struct RouteRow: View {
    let route: Selection
    let subtitle: String?
    var checked = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: route.symbol).foregroundStyle(.secondary).frame(width: 16)
            LineBadge(selection: route)
            VStack(alignment: .leading, spacing: 0) {
                Text(route.destination)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if checked {
                Image(systemName: "checkmark").foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }
}

struct BoardView: View {
    let board: Board
    @Environment(\.openWindow) private var openWindow
    @State private var showRoutes = false

    private var header: some View {
        HStack(spacing: 8) {
            if let selection = board.selection {
                LineBadge(selection: selection)
                VStack(alignment: .leading, spacing: 0) {
                    Text(selection.destination).font(.headline)
                    Text("from \(selection.stopName)").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text("No route yet").font(.headline)
                    Text("Pick a stop and line in Settings.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if board.routes.count > 1 {
                Spacer(minLength: 0)
                Image(systemName: showRoutes ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if board.routes.count > 1 {
                Button { showRoutes.toggle() } label: { header }.buttonStyle(.plain)
                if showRoutes {
                    ForEach(board.routes, id: \.key) { route in
                        Button {
                            board.select(route)
                            showRoutes = false
                        } label: {
                            RouteRow(route: route, subtitle: "from \(route.stopName)",
                                     checked: route.key == board.selection?.key)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                header
            }

            Divider()

            if !board.notices.isEmpty {
                ForEach(board.notices) { notice in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(notice.title).font(.caption.weight(.semibold))
                            if let detail = notice.detail {
                                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .help(notice.detail ?? notice.title)
                    }
                }
                Divider()
            }

            if board.calls.isEmpty && board.selection != nil {
                Text(board.error ?? "Loading…").foregroundStyle(.secondary)
            }
            ForEach(board.calls) { call in
                HStack {
                    Circle().fill(call.realtime ? .green : .secondary).frame(width: 6, height: 6)
                        .help(call.realtime ? "Live" : "Scheduled")
                    Text(call.expectedDepartureTime, format: .dateTime.hour().minute())
                        .monospacedDigit().strikethrough(call.cancellation)
                    Spacer()
                    if call.cancellation {
                        Text("cancelled").foregroundStyle(.red)
                    } else {
                        Text(call.countdown)
                            .monospacedDigit().foregroundStyle(call.minutes < 5 ? .primary : .secondary)
                    }
                }
            }

            Divider()

            HStack {
                if let updated = board.updated {
                    Text("Updated \(updated.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    // Lets the Settings window take keyboard focus.
                    NSApp.setActivationPolicy(.regular)
                    openWindow(id: "settings")
                    NSApp.activate()
                } label: {
                    Image(systemName: "gearshape")
                }
                .controlSize(.small).help("Settings")
                Button("Quit") { NSApp.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 240)
    }
}

struct SettingsView: View {
    let board: Board
    @State private var query = ""
    @State private var stops: [Stop] = []
    @State private var picked: Stop?
    @State private var options: [Selection] = []
    @State private var error: String?
    @FocusState private var searchFocused: Bool
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var scrollbarShown = false
    @State private var updating = false
    @State private var updateStatus: String?

    /// The source folder recorded by build.sh.
    private let sourceFolder = Bundle.main.object(forInfoDictionaryKey: "OSLAvgangsBarSource") as? String
    private static let updateLog = NSHomeDirectory() + "/Library/Logs/OSLAvgangsBar-update.log"

    var body: some View {
        Form {
            Section("Showing") {
                if let selection = board.selection {
                    RouteRow(route: selection, subtitle: "from \(selection.stopName)")
                    Button(board.isSaved(selection) ? "Saved" : "Save route") { board.saveCurrentRoute() }
                        .disabled(board.isSaved(selection))
                } else {
                    Text("No route yet. Search for a stop below.").foregroundStyle(.secondary)
                }
            }

            if !board.routes.isEmpty {
                Section("Saved routes") {
                    ForEach(board.routes, id: \.key) { route in
                        HStack {
                            Button { board.select(route) } label: {
                                RouteRow(route: route, subtitle: "from \(route.stopName)",
                                         checked: route.key == board.selection?.key)
                            }
                            .buttonStyle(.plain)
                            Button { board.removeRoute(route) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help("Remove route")
                        }
                    }
                }
            }

            Section("Stop") {
                TextField("Search", text: $query,
                          prompt: searchFocused ? nil : Text("Search for a stop in Oslo"))
                    .labelsHidden()
                    .focused($searchFocused)
                ForEach(stops) { stop in
                    Button(stop.name) { pick(stop) }.buttonStyle(.plain)
                }
            }

            if let picked {
                Section("Lines from \(picked.name)") {
                    if options.isEmpty { Text(error ?? "Loading…").foregroundStyle(.secondary) }
                    ForEach(options, id: \.self) { option in
                        Button { board.select(option) } label: {
                            RouteRow(route: option, subtitle: option.platform.map { "Platform \($0)" },
                                     checked: option.key == board.selection?.key)
                        }
                            .buttonStyle(.plain)
                    }
                }
            }

            Section {
                Toggle("Open at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { on in
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch {
                            loginError = error.localizedDescription
                        }
                        loginStatus = SMAppService.mainApp.status
                    }))
                if loginStatus == .requiresApproval {
                    Button("Approve in System Settings → Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Update")
                        Text(updateStatus ?? "Pulls, rebuilds and restarts from \(sourceFolder ?? "the source folder")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Update and restart") { runUpdate() }.disabled(updating)
                }
            } header: {
                Text("General")
            } footer: {
                VStack(spacing: 4) {
                    Text("OSLAvgangsBar \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                    Text("Contains data under the Norwegian Licence for Open Government Data (NLOD) made available by Entur AS")
                    Link(destination: URL(string: "https://github.com/benjaminkifle/OSLAvgangsBar")!) {
                        Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(.top, 8)
            }
        }
        .formStyle(.grouped)
        // Makes room for an always-visible scrollbar while the form scrolls.
        .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height > $0.containerSize.height } action: { _, overflows in
            scrollbarShown = overflows && NSScroller.preferredScrollerStyle == .legacy
        }
        .contentMargins(.trailing, scrollbarShown ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0,
                        for: .scrollContent)
        .frame(width: 380, height: 480)
        .onDisappear { NSApp.setActivationPolicy(.accessory) }
        .task(id: query) {
            guard !query.isEmpty else { stops = []; return }
            do {
                try await Task.sleep(for: .milliseconds(300))  // debounce typing
                stops = try await searchStops(query)
            } catch is CancellationError {
            } catch {
                stops = []
            }
        }
    }

    /// Pulls the latest code (if the folder tracks a remote), then runs build.sh, logging to `updateLog`.
    private func runUpdate() {
        guard let sourceFolder, FileManager.default.fileExists(atPath: sourceFolder + "/build.sh") else {
            updateStatus = "Source folder not found: \(sourceFolder ?? "unknown")"
            return
        }
        FileManager.default.createFile(atPath: Self.updateLog, contents: nil)
        guard let log = FileHandle(forWritingAtPath: Self.updateLog) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", #"cd "$1" && if git rev-parse -q --verify '@{u}' >/dev/null 2>&1; then git pull --ff-only; fi && ./build.sh"#,
                       "update", sourceFolder]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        p.standardOutput = log
        p.standardError = log
        // Only runs if build.sh did not restart the app.
        p.terminationHandler = { proc in
            Task { @MainActor in
                updating = false
                updateStatus = proc.terminationStatus == 0
                    ? "Installed, but this copy wasn't restarted. Quit and reopen it."
                    : "Update failed (exit \(proc.terminationStatus)). See ~/Library/Logs/OSLAvgangsBar-update.log"
            }
        }
        do {
            try p.run()
            updating = true
            updateStatus = "Updating… the app restarts when it's done"
        } catch {
            updateStatus = error.localizedDescription
        }
    }

    private func pick(_ stop: Stop) {
        picked = stop
        query = ""
        options = []
        error = nil
        Task {
            do { options = try await lineOptions(at: stop) }
            catch { self.error = error.localizedDescription }
        }
    }
}

@main
struct OSLAvgangsBarApp: App {
    @State private var board = Board()

    var body: some Scene {
        MenuBarExtra {
            BoardView(board: board)
        } label: {
            Image(systemName: board.selection?.symbol ?? "tram.fill")
            Text(board.label)
        }
        .menuBarExtraStyle(.window)

        Window("OSLAvgangsBar Settings", id: "settings") {
            SettingsView(board: board)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

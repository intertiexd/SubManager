import SwiftUI
import AppKit

@MainActor
final class SubManagerViewModel: ObservableObject {
    @Published var serverAddress: String {
        didSet { UserDefaults.standard.set(serverAddress, forKey: "submgr_address") }
    }
    @Published var authMode: AuthMode = .sshKey
    @Published var sshKeyPath: String {
        didSet { UserDefaults.standard.set(sshKeyPath, forKey: "submgr_keypath") }
    }
    @Published var password: String = ""
    @Published var dnsResolver: DNSResolver = .cloudflare

    @Published var isConnected: Bool = false
    @Published var isLoading: Bool = false
    @Published var isLookingUpPTR: Bool = false
    @Published var isApplying: Bool = false

    @Published var serverStatus = ServerStatusInfo()
    @Published var nodes: [TargetNode] = []
    @Published var originalNodes: [TargetNode] = []
    @Published var selectedProtocolByNode: [String: NodeProtocol] = [:]
    @Published var expandedURINodes: Set<String> = []

    @Published var statusMessage: String? = nil
    @Published var isError: Bool = false

    var hasUnsavedChanges: Bool {
        isConnected && nodes != originalNodes
    }

    init() {
        self.serverAddress = UserDefaults.standard.string(forKey: "submgr_address") ?? ""
        self.sshKeyPath = UserDefaults.standard.string(forKey: "submgr_keypath") ?? "~/.ssh/id_ed25519"
    }

    private var connectionParams: SSHConnectionParams {
        SSHConnectionParams(
            address: serverAddress,
            authMode: authMode,
            keyPath: sshKeyPath,
            password: password
        )
    }

    func chooseSSHKey() {
        let panel = NSOpenPanel()
        panel.title = "Choose SSH Private Key"
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let sshDir = URL(fileURLWithPath: ("~/.ssh" as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: sshDir.path) {
            panel.directoryURL = sshDir
        }
        if panel.runModal() == .OK, let url = panel.url {
            sshKeyPath = url.path
        }
    }

    func disconnect() {
        isConnected = false
        isLoading = false
        isLookingUpPTR = false
        isApplying = false
        serverStatus = ServerStatusInfo()
        nodes = []
        originalNodes = []
        selectedProtocolByNode = [:]
        expandedURINodes = []
        isError = false
        statusMessage = "Disconnected."
    }

    func connect() {
        guard !isLoading else { return }
        isLoading = true
        statusMessage = "Connecting via SSH and fetching server status..."
        isError = false

        let params = connectionParams
        let resolver = dnsResolver

        Task {
            do {
                let payload = try await SSHService.shared.fetchServerAndNodes(params: params, resolver: resolver)
                self.serverStatus = payload.server
                self.nodes = payload.nodes
                self.originalNodes = payload.nodes
                for node in payload.nodes {
                    if self.selectedProtocolByNode[node.id] == nil {
                        self.selectedProtocolByNode[node.id] = node.hasHysteria2 ? .hysteria2 : .vless
                    }
                }
                self.isConnected = true
                self.isLoading = false
                self.isError = false
                self.statusMessage = "Connected to \(payload.server.ip) — loaded \(payload.nodes.count) target node(s)."
            } catch {
                self.isLoading = false
                self.isError = true
                self.statusMessage = error.localizedDescription
            }
        }
    }

    func refreshPTR() {
        guard isConnected, !serverStatus.ip.isEmpty else { return }
        isLookingUpPTR = true
        let params = connectionParams
        let ip = serverStatus.ip
        let resolver = dnsResolver

        Task {
            do {
                let ptr = try await SSHService.shared.lookupPTR(params: params, ip: ip, resolver: resolver)
                self.serverStatus.ptr = ptr
                self.isLookingUpPTR = false
            } catch {
                self.serverStatus.ptr = "(lookup failed)"
                self.isLookingUpPTR = false
            }
        }
    }

    func applyChanges() {
        guard isConnected, !isApplying else { return }
        isApplying = true
        statusMessage = "Uploading and applying subscription..."
        isError = false

        let params = connectionParams
        let subPath = serverStatus.subFilePath
        let currentNodes = nodes

        Task {
            do {
                try await SSHService.shared.applySubscription(params: params, subFilePath: subPath, nodes: currentNodes)
                self.originalNodes = currentNodes
                self.isApplying = false
                self.isError = false
                self.statusMessage = "Applied successfully! Backup saved to \(subPath).bak"
            } catch {
                self.isApplying = false
                self.isError = true
                self.statusMessage = "Apply failed: \(error.localizedDescription)"
            }
        }
    }

    func displayNameBinding(for nodeID: String, proto: NodeProtocol) -> Binding<String> {
        Binding(
            get: {
                guard let node = self.nodes.first(where: { $0.id == nodeID }),
                      let entry = node.entries.first(where: { $0.proto == proto.rawValue }) else {
                    return ""
                }
                return entry.displayName
            },
            set: { newValue in
                guard let nIdx = self.nodes.firstIndex(where: { $0.id == nodeID }),
                      let eIdx = self.nodes[nIdx].entries.firstIndex(where: { $0.proto == proto.rawValue }) else {
                    return
                }
                self.nodes[nIdx].entries[eIdx].displayName = newValue
            }
        )
    }

    func rawURIBinding(for nodeID: String, proto: NodeProtocol) -> Binding<String> {
        Binding(
            get: {
                guard let node = self.nodes.first(where: { $0.id == nodeID }),
                      let entry = node.entries.first(where: { $0.proto == proto.rawValue }) else {
                    return ""
                }
                return entry.baseURI
            },
            set: { newValue in
                guard let nIdx = self.nodes.firstIndex(where: { $0.id == nodeID }),
                      let eIdx = self.nodes[nIdx].entries.firstIndex(where: { $0.proto == proto.rawValue }) else {
                    return
                }
                self.nodes[nIdx].entries[eIdx].baseURI = newValue
            }
        )
    }

    func deleteEntry(nodeID: String, proto: NodeProtocol) {
        guard let nIdx = nodes.firstIndex(where: { $0.id == nodeID }) else { return }
        nodes[nIdx].entries.removeAll { $0.proto == proto.rawValue }
        nodes[nIdx].hasHysteria2 = nodes[nIdx].entries.contains { $0.proto == "hysteria2" }
        nodes[nIdx].hasVless = nodes[nIdx].entries.contains { $0.proto == "vless" }
        if nodes[nIdx].entries.isEmpty {
            nodes.remove(at: nIdx)
        } else {
            selectedProtocolByNode[nodeID] = nodes[nIdx].hasHysteria2 ? .hysteria2 : .vless
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = SubManagerViewModel()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    connectionCard

                    if let msg = vm.statusMessage {
                        statusBanner(message: msg, isError: vm.isError)
                    }

                    if vm.isConnected {
                        serverStatusCard
                        ForEach(vm.nodes) { node in
                            nodeCard(node)
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 620, minHeight: 680)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var headerBar: some View {
        HStack {
            HStack(spacing: 10) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.blue)
                Text("SubManager")
                    .font(.system(size: 20, weight: .bold))
                if vm.isConnected {
                    Text("Connected")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.16))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                }
            }

            Spacer()

            if vm.hasUnsavedChanges {
                Text("Unsaved changes")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.trailing, 4)
            }

            if vm.isConnected {
                Button {
                    vm.disconnect()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.slash.fill")
                        Text("Disconnect")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(vm.isLoading || vm.isApplying)
            }

            Button {
                vm.applyChanges()
            } label: {
                HStack(spacing: 6) {
                    if vm.isApplying {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                    }
                    Text("Apply")
                }
                .frame(minWidth: 82)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!vm.isConnected || vm.isApplying || !vm.hasUnsavedChanges)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var connectionCard: some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("Server address")
                        .fontWeight(.medium)
                        .frame(width: 120, alignment: .leading)
                    TextField("my-vps or root@203.0.113.10", text: $vm.serverAddress)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { vm.connect() }
                }

                GridRow {
                    Text("Password")
                        .fontWeight(.medium)
                    HStack(spacing: 12) {
                        Toggle(isOn: Binding(
                            get: { vm.authMode == .password },
                            set: { vm.authMode = $0 ? .password : .sshKey }
                        )) {
                            Text(vm.authMode == .password ? "Use Password" : "Use SSH Key")
                                .foregroundStyle(.secondary)
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        if vm.authMode == .password {
                            SecureField("Enter SSH password", text: $vm.password)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { vm.connect() }
                        }
                    }
                }

                if vm.authMode == .sshKey {
                    GridRow {
                        Text("SSH")
                            .fontWeight(.medium)
                        HStack(spacing: 8) {
                            TextField("~/.ssh/id_ed25519", text: $vm.sshKeyPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                            Button("Upload here") {
                                vm.chooseSSHKey()
                            }
                        }
                    }
                }

                GridRow {
                    Color.clear.frame(height: 1)
                    HStack {
                        Button {
                            vm.connect()
                        } label: {
                            HStack(spacing: 6) {
                                if vm.isLoading {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "bolt.horizontal.fill")
                                }
                                Text(vm.isConnected ? "Reconnect / Refresh" : "Connect")
                            }
                            .frame(minWidth: 110)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.isLoading)

                        if !vm.serverStatus.subFilePath.isEmpty {
                            Text(vm.serverStatus.subFilePath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            .padding(8)
        }
    }

    private var serverStatusCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Server Status", systemImage: "server.rack")
                        .font(.headline)
                    Spacer()
                }
                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
                    infoRow("IP", value: vm.serverStatus.ip, monospaced: true, copyable: true)
                    infoRow("ISP", value: vm.serverStatus.isp)
                    ipTypeRow("IP Type", value: vm.serverStatus.ipType)
                    infoRow("Location", value: vm.serverStatus.location)

                    GridRow {
                        Text("NSLookup")
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                            .frame(width: 120, alignment: .leading)
                        HStack(spacing: 10) {
                            if vm.isLookingUpPTR {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(vm.serverStatus.ptr.isEmpty ? "—" : vm.serverStatus.ptr)
                                    .font(.system(.body, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Picker("", selection: $vm.dnsResolver) {
                                ForEach(DNSResolver.allCases) { r in
                                    Text(r.rawValue).tag(r)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 105)
                            .onChange(of: vm.dnsResolver) { _, _ in
                                vm.refreshPTR()
                            }
                        }
                    }

                    GridRow {
                        Text("vnstat")
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(vm.serverStatus.vnstatSummary)
                                .font(.system(.body, design: .monospaced))
                            ProgressView(value: vm.serverStatus.vnstatProgress)
                                .tint(vm.serverStatus.vnstatProgress > 0.85 ? .red : .blue)
                        }
                    }
                }
            }
            .padding(8)
        }
    }

    private func nodeCard(_ node: TargetNode) -> some View {
        let selectedProto = Binding<NodeProtocol>(
            get: { vm.selectedProtocolByNode[node.id] ?? (node.hasHysteria2 ? .hysteria2 : .vless) },
            set: { vm.selectedProtocolByNode[node.id] = $0 }
        )
        let activeProto = selectedProto.wrappedValue
        let hasActiveProto = node.entries.contains { $0.proto == activeProto.rawValue }
        let isURIExpanded = vm.expandedURINodes.contains(node.id)

        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Node #\(node.index)", systemImage: "globe.asia.australia.fill")
                        .font(.headline)
                    if node.targetHost != node.ip && !node.targetHost.isEmpty {
                        Text(node.targetHost)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    Spacer()
                }
                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
                    infoRow("IP", value: node.ip, monospaced: true, copyable: true)
                    infoRow("ISP", value: node.isp)
                    ipTypeRow("IP Type", value: node.ipType)
                    infoRow("Location", value: node.location)

                    GridRow {
                        Text("Enabled Protocol")
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                            .frame(width: 120, alignment: .leading)
                        HStack(spacing: 18) {
                            readOnlyCheckbox(label: "Hysteria2", checked: node.hasHysteria2)
                            readOnlyCheckbox(label: "VLESS", checked: node.hasVless)
                        }
                    }

                    GridRow {
                        Text("Protocol")
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Picker("", selection: selectedProto) {
                                ForEach(NodeProtocol.allCases) { p in
                                    Text(p.rawValue).tag(p)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 130)

                            if hasActiveProto {
                                Button(isURIExpanded ? "Hide URI" : "Edit URI") {
                                    if isURIExpanded {
                                        vm.expandedURINodes.remove(node.id)
                                    } else {
                                        vm.expandedURINodes.insert(node.id)
                                    }
                                }
                                .controlSize(.small)

                                Spacer()

                                Button(role: .destructive) {
                                    vm.deleteEntry(nodeID: node.id, proto: activeProto)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove \(activeProto.displayLabel) entry from subscription")
                            }
                        }
                    }

                    GridRow {
                        Text("Node display name")
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                            .frame(width: 120, alignment: .leading)
                        if hasActiveProto {
                            TextField("Display name in client", text: vm.displayNameBinding(for: node.id, proto: activeProto))
                                .textFieldStyle(.roundedBorder)
                        } else {
                            Text("Not configured for \(activeProto.displayLabel)")
                                .foregroundStyle(.tertiary)
                                .italic()
                        }
                    }

                    if isURIExpanded && hasActiveProto {
                        GridRow {
                            Text("Base URI")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("Base URI (without #name)", text: vm.rawURIBinding(for: node.id, proto: activeProto))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                        }
                    }
                }
            }
            .padding(8)
        }
    }

    private func infoRow(_ label: String, value: String, monospaced: Bool = false, copyable: Bool = false) -> some View {
        GridRow {
            Text(label)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
            HStack(spacing: 8) {
                Text(value.isEmpty ? "—" : value)
                    .font(monospaced ? .system(.body, design: .monospaced) : .body)
                    .textSelection(.enabled)
                if copyable && !value.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Copy \(label)")
                }
            }
        }
    }

    private func ipTypeRow(_ label: String, value: String) -> some View {
        let color: Color = value.contains("Residential") ? .green : (value.contains("Hosting") ? .orange : .blue)
        return GridRow {
            Text(label)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(color.opacity(0.15))
                .foregroundStyle(color)
                .clipShape(Capsule())
        }
    }

    private func readOnlyCheckbox(label: String, checked: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? .blue : .secondary.opacity(0.5))
            Text(label)
                .foregroundStyle(checked ? .primary : .secondary)
        }
        .allowsHitTesting(false)
    }

    private func statusBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? .red : .blue)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(10)
        .background((isError ? Color.red : Color.blue).opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

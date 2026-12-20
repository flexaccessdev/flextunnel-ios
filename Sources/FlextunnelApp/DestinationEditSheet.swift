import SwiftUI

/// Editable copy of a destination driving its sheet. The rule lists are edited
/// as text — one rule per line, or separated by commas or spaces.
struct DestinationDraft: Identifiable {
    /// The destination's id: the existing one's, or a fresh one for Add.
    let id: String
    let isNew: Bool
    var name = ""
    var serverNodeID = ""
    var serverFingerprint = ""
    var routedDomains = ""
    var routedCIDRs = ""

    init() {
        id = UUID().uuidString
        isNew = true
    }

    init(destination: ClientStore.Destination) {
        id = destination.id
        isNew = false
        name = destination.name
        serverNodeID = destination.serverNodeID
        serverFingerprint = destination.serverFingerprint
        routedDomains = destination.routedDomains.joined(separator: "\n")
        routedCIDRs = destination.routedCIDRs.joined(separator: "\n")
    }

    /// The destination as typed; `ClientStore.validated` normalizes it.
    var destination: ClientStore.Destination {
        ClientStore.Destination(
            id: id,
            name: name,
            serverNodeID: serverNodeID,
            serverFingerprint: serverFingerprint,
            routedDomains: ClientStore.splitRules(routedDomains),
            routedCIDRs: ClientStore.splitRules(routedCIDRs))
    }

    /// Nothing typed yet, so there is nothing to complain about.
    var isPristine: Bool {
        name.isEmpty && serverNodeID.isEmpty && serverFingerprint.isEmpty
            && routedDomains.isEmpty && routedCIDRs.isEmpty
    }
}

/// Where the editor's "Fetch from Server" stands.
enum RoutesFetch: Equatable {
    case idle
    /// The server was asked; the id tells this request's answer from one to an
    /// earlier request, or for a server the draft has since been pointed away
    /// from.
    case fetching(UUID)
    /// The rule fields were filled from the server's answer; what to say.
    case filled(String)
    case failed(String)
}

/// Add or edit one destination: the name a server goes by on this client, the
/// server's node id and the fingerprint of the key it proves, and the further
/// hosts routed through it.
struct DestinationEditSheet: View {
    @State var draft: DestinationDraft
    /// The client's key and relays, with which the draft's server can be asked
    /// what it routes; nil while no auth key is picked.
    let routesAccess: ServerRoutes.Access?
    /// The store's check of the draft against its rules and the other
    /// destinations.
    let validate: (ClientStore.Destination) -> Result<ClientStore.Destination, ClientStore.ValidationError>
    let onSave: (ClientStore.Destination) -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false
    @State private var routesFetch = RoutesFetch.idle

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. nas)", text: $draft.name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                        .accessibilityIdentifier("destination.name")
                    // One line: wrapped, the id would be hyphenated at the break.
                    TextField("Server node id", text: serverNodeID)
                        .font(.callout.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("destination.serverNodeID")
                    TextField("Server key fingerprint (SHA384:…)", text: serverFingerprint)
                        .font(.callout.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("destination.serverFingerprint")
                } header: {
                    Text("Server")
                } footer: {
                    Text("The name is yours to pick — one word of letters, digits and "
                        + "hyphens, unique among the destinations. "
                        + "\(RouteTable.loopbackHost(loopbackLabel)) with a port is that port "
                        + "on the server itself — the server's own localhost, unless the "
                        + "server turns its loopback off. The server "
                        + "shows its node id and key fingerprint at startup; this device "
                        + "connects only to a server that proves the key behind the "
                        + "fingerprint.")
                }

                Section {
                    TextField("Domains (e.g. *.corp.example)", text: rules(\.routedDomains), axis: .vertical)
                        .font(.callout.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .lineLimit(1...6)
                        .accessibilityIdentifier("destination.routedDomains")
                    TextField("IP ranges (e.g. 10.0.0.0/8)", text: rules(\.routedCIDRs), axis: .vertical)
                        .font(.callout.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .lineLimit(1...6)
                        .accessibilityIdentifier("destination.routedCIDRs")
                    Button {
                        fetchRoutes()
                    } label: {
                        HStack {
                            Label("Fetch from Server", systemImage: "arrow.down.circle")
                            Spacer()
                            if isFetchingRoutes { ProgressView() }
                        }
                    }
                    .disabled(routesBlocker != nil || isFetchingRoutes)
                    .accessibilityIdentifier("destination.fetchRoutes")
                    if let note = routesNote {
                        Text(note.text)
                            .font(.footnote)
                            .foregroundStyle(note.isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                            .accessibilityIdentifier("destination.fetchRoutesNote")
                    }
                } header: {
                    Text("Also send through it")
                } footer: {
                    Text("Optional. One rule per line. A domain is an exact name, "
                        + "*.suffix for its subdomains, or * for every name; an IP range "
                        + "covers IP-address targets only, never names. The server must "
                        + "route them too — its own list is what it allows, and Fetch "
                        + "from Server replaces both fields with it. Anything on "
                        + "no destination's list connects directly from this device.")
                }

                if !draft.isNew {
                    Section {
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label("Delete Destination", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .navigationTitle(draft.isNew ? "Add Destination" : "Edit Destination")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if case .success(let destination) = checked {
                            onSave(destination)
                            dismiss()
                        }
                    }
                    .disabled(problem != nil)
                    .accessibilityIdentifier("destination.save")
                }
            }
            // Pinned above the keyboard: in the form it would sit below the
            // fields, out of sight while one of them is being typed in.
            .safeAreaInset(edge: .bottom) {
                if let message = validationMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(.bar)
                        .accessibilityIdentifier("destination.error")
                }
            }
            .confirmationDialog(
                "Delete this destination?",
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Delete \(draft.name)", role: .destructive) {
                    onDelete()
                    dismiss()
                }
            } message: {
                Text("Port forwards to hosts only it routes stop working until "
                    + "another destination routes them.")
            }
        }
    }

    /// The draft's name as the loopback host shows it, or a placeholder while
    /// it is not a valid name yet.
    private var loopbackLabel: String {
        (try? ClientStore.validatedName(draft.name).get()) ?? "<name>"
    }

    private var checked: Result<ClientStore.Destination, ClientStore.ValidationError> {
        validate(draft.destination)
    }

    /// Why the draft can't be saved as it stands, or nil when it can.
    private var problem: String? {
        if case .failure(let error) = checked { return error.message }
        return nil
    }

    private var validationMessage: String? {
        draft.isPristine ? nil : problem
    }

    // MARK: - Fetch from Server

    private var isFetchingRoutes: Bool {
        if case .fetching = routesFetch { return true }
        return false
    }

    /// What is still missing before the server can be asked, or nil.
    private var routesBlocker: String? {
        if ClientStore.nodeKey(draft.serverNodeID) == nil {
            return "Enter the server node id to fetch the server's own list."
        }
        if !ClientStore.isFingerprint(draft.serverFingerprint) {
            return "Enter the server key fingerprint to fetch the server's own list."
        }
        guard let access = routesAccess else {
            return "Pick an auth key on the setup screen to fetch the server's own list."
        }
        // The core refuses the request for it before asking the server.
        if let problem = ClientStore.excludeDirectPathsProblem(access.excludeDirectPaths) {
            return problem + " Correct it on the setup screen to fetch the server's own list."
        }
        return nil
    }

    /// The line under the button: the outcome of the last fetch, or what it
    /// is waiting for.
    private var routesNote: (text: String, isProblem: Bool)? {
        switch routesFetch {
        case .fetching: return (text: "Asking the server…", isProblem: false)
        case .filled(let note): return (text: note, isProblem: false)
        case .failed(let reason): return (text: reason, isProblem: true)
        case .idle: return routesBlocker.map { (text: $0, isProblem: false) }
        }
    }

    // The fields a fetch depends on are edited through bindings that call
    // the fetch off with the edit itself. A change handler would do it only
    // with the next view update, and an answer landing in between would still
    // be taken: over what was just typed, or for the server the id named
    // before.

    /// The server node id. An answer on its way is for the server the id
    /// named, and an outcome shown no longer describes the form.
    private var serverNodeID: Binding<String> {
        serverField(\.serverNodeID)
    }

    /// The server key fingerprint: like the node id, part of which server is
    /// asked — an answer on its way was proven against the one it replaces.
    private var serverFingerprint: Binding<String> {
        serverField(\.serverFingerprint)
    }

    /// A field naming the server to ask: an edit drops an answer on its way
    /// and the outcome shown.
    private func serverField(_ field: WritableKeyPath<DestinationDraft, String>) -> Binding<String> {
        Binding(
            get: { draft[keyPath: field] },
            set: { edited in
                guard edited != draft[keyPath: field] else { return }
                draft[keyPath: field] = edited
                routesFetch = .idle
            })
    }

    /// One of the two rule fields. An answer on its way would replace both —
    /// what is typed into one meanwhile included — so an edit calls it off.
    private func rules(_ field: WritableKeyPath<DestinationDraft, String>) -> Binding<String> {
        Binding(
            get: { draft[keyPath: field] },
            set: { edited in
                guard edited != draft[keyPath: field] else { return }
                draft[keyPath: field] = edited
                if isFetchingRoutes { routesFetch = .idle }
            })
    }

    /// What to say for a failed fetch, from the core's message. Its
    /// "Authentication failed" covers two refusals: a server that proved
    /// another key than the fingerprint names, and one that does not know
    /// this device's key.
    nonisolated static func fetchFailureNote(_ message: String) -> String {
        guard message.hasPrefix("Authentication failed") else { return message }
        if message.contains("did not prove the key") {
            return "The server did not prove the key this fingerprint names. Check it "
                + "against the fingerprint the server shows."
        }
        return "The server refused this device's key. Add its public key ID to the "
            + "server's authorized-clients file first."
    }

    /// Ask the draft's server what it routes and put its lists in the two rule
    /// fields, replacing what they held; a failure leaves them alone. Nothing
    /// is saved — that stays with Save. The editor stays usable meanwhile, and
    /// an answer that is no longer waited for is dropped.
    private func fetchRoutes() {
        guard let access = routesAccess, routesBlocker == nil, !isFetchingRoutes else { return }
        let request = UUID()
        let node = draft.serverNodeID
        let fingerprint = draft.serverFingerprint
        routesFetch = .fetching(request)
        Task {
            let result = await ServerRoutes.fetch(
                serverNodeID: node, serverFingerprint: fingerprint, access: access)
            guard routesFetch == .fetching(request) else { return }
            switch result {
            case .success(let routes):
                if let odd = routes.entryThatIsNotOneRule {
                    routesFetch = .failed(
                        "The server lists \"\(odd)\", which these fields cannot hold as one "
                            + "rule. Nothing was filled in.")
                    return
                }
                routesFetch = .filled(routes.filledNote)
                draft.routedDomains = routes.domains.joined(separator: "\n")
                draft.routedCIDRs = routes.cidrs.joined(separator: "\n")
            case .failure(let failure):
                routesFetch = .failed(Self.fetchFailureNote(failure.message))
            }
        }
    }
}

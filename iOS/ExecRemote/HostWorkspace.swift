import Foundation
import Observation
import ExecRemote

/// Keeps each host's sessions, drafts and transcript cache in its own store.
/// Only the selected store is given a foreground observer or allowed to connect.
@MainActor @Observable final class HostWorkspace {
    private var directory = SavedHosts()
    private var isChangingHost = false
    private var didLoadDirectory = false
    private let emptyStore = RemoteStore(hostIsActive: false)
    private(set) var activeStore: RemoteStore
    @ObservationIgnored private var stores: [UUID: RemoteStore] = [:]
    @ObservationIgnored private var scene: RemoteStore.SceneState?
    private let load: () throws -> SavedHosts
    private let save: (SavedHosts) throws -> Void
    private let makeStore: (SavedHost, @escaping (PairingUpdate) throws -> Void) -> RemoteStore

    var savedHosts: [SavedHost] { directory.hosts }
    var selectedHostID: UUID? { directory.selectedID }
    var canChangeHost: Bool {
        didLoadDirectory && !isChangingHost && !activeStore.hasPendingCommands && !activeStore.settings.hasUnsavedChanges
    }

    init(load: @escaping () throws -> SavedHosts = { try DeviceStore.loadHosts() },
         save: @escaping (SavedHosts) throws -> Void = { try DeviceStore.saveHosts($0) },
         makeStore: @escaping (SavedHost, @escaping (PairingUpdate) throws -> Void) -> RemoteStore) {
        self.load = load
        self.save = save
        self.makeStore = makeStore
        activeStore = emptyStore
        loadDirectoryIfNeeded()
    }

    private func loadDirectoryIfNeeded() {
        guard !didLoadDirectory else { return }
        do {
            directory = try load()
            if let record = directory.hosts.first(where: { $0.id == directory.selectedID }) ?? directory.hosts.first {
                directory.selectedID = record.id
                activeStore = store(for: record)
                activeStore.activateHost()
            } else {
                directory.selectedID = nil
            }
            emptyStore.error = nil
            didLoadDirectory = true
        } catch {
            // A Keychain read failure is not an empty directory. Retry next time
            // the app becomes active, without overwriting anything we couldn't read.
            emptyStore.error = error.localizedDescription
        }
    }

    func sceneChanged(_ state: RemoteStore.SceneState) {
        guard state != .inactive else { return }
        scene = state
        if state == .active { loadDirectoryIfNeeded() }
        if !isChangingHost, selectedHostID != nil { activeStore.sceneChanged(state) }
    }

    func selectHost(_ id: UUID) async {
        guard canChangeHost, selectedHostID != id, savedHosts.contains(where: { $0.id == id }) else { return }
        var next = directory
        next.selectedID = id
        await applyHostChange(to: next)
    }

    func pair(_ text: String) async {
        guard canChangeHost else { return }
        do {
            let invitation = try PairingInvitation.parse(text)
            var next = directory
            if let index = next.hosts.firstIndex(where: {
                $0.credential.invitation.route == invitation.route && $0.credential.invitation.hostKey == invitation.hostKey
            }) {
                // A fresh invitation can recover a revoked or interrupted pairing,
                // but should not register a second device or discard this host's cache.
                next.hosts[index].credential.invitation = invitation
                next.selectedID = next.hosts[index].id
                await applyHostChange(to: next, replacingCredential: true)
            } else {
                let record = SavedHost(name: nextHostName(),
                                       credential: PairedHost(invitation: invitation, deviceName: ClientLabel.fallback))
                next.hosts.append(record)
                next.selectedID = record.id
                await applyHostChange(to: next)
            }
        } catch { activeStore.error = error.localizedDescription }
    }

    func renameHost(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canChangeHost, !name.isEmpty, let index = savedHosts.firstIndex(where: { $0.id == id }) else { return }
        guard !savedHosts.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            activeStore.error = "Another host already uses that name."
            return
        }
        var next = directory
        next.hosts[index].name = name
        do {
            try save(next)
            directory = next
        } catch { activeStore.error = error.localizedDescription }
    }

    func setHostTypeOverride(_ type: RemoteHostType?, for id: UUID) {
        // Purely local appearance: editing an inactive host must not select or connect it.
        guard didLoadDirectory, !isChangingHost, let index = savedHosts.firstIndex(where: { $0.id == id }),
              savedHosts[index].hostTypeOverride != type else { return }
        var next = directory
        next.hosts[index].hostTypeOverride = type
        do {
            try save(next)
            directory = next
        } catch { activeStore.error = error.localizedDescription }
    }

    func forgetHost(_ id: UUID) async {
        guard canChangeHost, let index = savedHosts.firstIndex(where: { $0.id == id }) else { return }
        var next = directory
        let forgotten = next.hosts.remove(at: index)
        if id == selectedHostID { next.selectedID = next.hosts.first?.id }
        await applyHostChange(to: next, forgetting: forgotten)
    }

    private func nextHostName() -> String {
        let names = Set(savedHosts.map { $0.name.lowercased() })
        if savedHosts.isEmpty { return "Host" }
        var number = savedHosts.count + 1
        while names.contains("host \(number)") { number += 1 }
        return "Host \(number)"
    }

    private func applyHostChange(to next: SavedHosts, forgetting forgotten: SavedHost? = nil,
                                 replacingCredential: Bool = false) async {
        do {
            // Commit the selected ID and, when pairing, the device private key
            // before connecting. Losing the handshake ACK must not lose its key.
            try save(next)
        } catch {
            activeStore.error = error.localizedDescription
            return
        }
        isChangingHost = true
        defer { isChangingHost = false }
        let changesActiveStore = selectedHostID != next.selectedID || replacingCredential
        if changesActiveStore, selectedHostID != nil { await activeStore.deactivateHost() }
        if let forgotten {
            // Even a host not opened this launch can have images on disk. Use its
            // store's cache without activating it or starting a connection.
            store(for: forgotten).purgeCachedImages()
            stores.removeValue(forKey: forgotten.id)
        }
        directory = next
        guard changesActiveStore else { return }
        if let record = next.hosts.first(where: { $0.id == next.selectedID }) {
            let store = store(for: record)
            if replacingCredential { store.replaceCredential(record.credential) }
            activeStore = store
            store.activateHost()
            if let scene { store.sceneChanged(scene) }
        } else {
            emptyStore.error = nil
            activeStore = emptyStore
        }
    }

    private func store(for record: SavedHost) -> RemoteStore {
        if let existing = stores[record.id] { return existing }
        let store = makeStore(record) { [weak self] update in
            guard let self, !isChangingHost, let index = directory.hosts.firstIndex(where: { $0.id == record.id }) else { return }
            // Merge into the current record, not the snapshot at connection start:
            // an override may have changed, and a legacy ready must not erase a known type.
            let current = directory.hosts[index]
            let discovered = update.reportedType ?? current.discoveredHostType
            guard current.credential.invitation.secret != update.credential.invitation.secret ||
                  current.discoveredHostType != discovered else { return }
            var next = directory
            next.hosts[index].credential = update.credential
            next.hosts[index].discoveredHostType = discovered
            try save(next)
            directory = next
        }
        stores[record.id] = store
        return store
    }
}

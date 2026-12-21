import Foundation

// Inspired by freefall's ElementTable / Executor. Never use AXValue (typed text)
// as a name, or allow a lookalike that took over the old row number.
struct RowIdentity: Equatable {
    let role, subrole, title, desc, identifier, url: String?
    let frame: CGRect

    init(_ e: UIElementInfo) {
        role = e.role
        subrole = e.subrole
        title = e.title
        desc = e.desc
        identifier = e.identifier
        url = e.url
        frame = e.frame
    }

    func validate(_ current: UIElementInfo) throws {
        guard role == current.role, subrole == current.subrole else { throw CUAError.stale("role") }
        guard title == current.title, desc == current.desc, identifier == current.identifier,
              url == current.url else { throw CUAError.stale("label") }
        let now = current.frame
        guard abs(frame.origin.x - now.origin.x) <= 1, abs(frame.origin.y - now.origin.y) <= 1,
              abs(frame.width - now.width) <= 1, abs(frame.height - now.height) <= 1
        else { throw CUAError.stale("frame") }
    }
}

/// Keep the current mapping and up to eight historical versions, without values or selections.
struct ElementHistory<Handle: Equatable> {
    private struct Table {
        let version: UInt64
        let pid: pid_t
        let process: AXProcessIdentity?
        let window: Handle?
        let handles: [Handle]
        let rows: [RowIdentity]
    }
    private var version = UInt64.random(in: 1 ... (1 << 52))
    private var current: Table?
    private let capacity = 8
    // Model reads refresh a process's pin. Internal lookups affect only the LRU.
    private var pins: [(pid: pid_t, version: UInt64)] = [] // oldest pin first
    private var tables: [Table] = [] // least recently used first

    mutating func pin(_ version: UInt64) {
        let entry = current?.version == version ? current : tables.first { $0.version == version }
        guard let entry else { return }
        pins.removeAll { $0.pid == entry.pid }
        pins.append((entry.pid, version))
        if pins.count > capacity {
            let oldest = pins.removeFirst()
            tables.removeAll { $0.version == oldest.version }
        }
    }

    /// Compare against the original frames of this version, not the previous read:
    /// ten successive 1 pt movements must not silently authorize a 10 pt displacement.
    mutating func update(pid: pid_t, process: AXProcessIdentity?, window: Handle?,
                         handles: [Handle], elements: [UIElementInfo]) -> UInt64 {
        precondition(handles.count == elements.count)
        if let old = current, old.pid == pid, old.process == process, old.window == window,
           handles.starts(with: old.handles),
           zip(old.rows, elements).allSatisfy({ (try? $0.0.validate($0.1)) != nil }) {
            // Expanding a capped read leaves all previously issued indices valid.
            if handles.count > old.handles.count {
                let extra = elements.dropFirst(old.rows.count).map(RowIdentity.init)
                current = Table(version: version, pid: pid, process: process, window: window,
                                handles: handles, rows: old.rows + extra)
            }
            return version
        }
        retire()
        version &+= 1
        current = Table(version: version, pid: pid, process: process, window: window,
                        handles: handles, rows: elements.map(RowIdentity.init))
        return version
    }

    mutating func retire() {
        if let current { archive(current) }
        current = nil
    }

    mutating func archive(_ state: AppState, process: AXProcessIdentity?, window: Handle?, handles: [Handle]) {
        guard state.elements.count == handles.count else { return }
        archive(Table(version: state.stateVersion, pid: state.pid, process: process, window: window,
                      handles: handles, rows: state.elements.map(RowIdentity.init)))
    }

    private mutating func archive(_ table: Table) {
        tables.removeAll { $0.version == table.version }
        tables.append(table)
        // If all eight historical versions are pinned, a newly retired internal
        // mapping is itself the only eligible victim.
        if tables.count > capacity, let victim = tables.firstIndex(where: { candidate in
            !pins.contains { $0.version == candidate.version }
        }) {
            tables.remove(at: victim)
        }
    }

    mutating func index(_ ref: ElementRef, in state: AppState, process: AXProcessIdentity?,
                        window: Handle?, handles: [Handle]) throws -> Int {
        guard let position = tables.firstIndex(where: { $0.version == ref.stateVersion }) else {
            throw CUAError.stale("gone")
        }
        let table = tables[position]
        guard table.rows.indices.contains(ref.index) else { throw CUAError.stale("gone") }
        guard table.pid == state.pid, table.process == process else { throw CUAError.stale("process") }
        guard table.window == window, let index = handles.firstIndex(of: table.handles[ref.index]),
              state.elements.indices.contains(index) else { throw CUAError.stale("gone") }
        try table.rows[ref.index].validate(state.elements[index])
        tables.remove(at: position)
        tables.append(table)
        return index
    }
}

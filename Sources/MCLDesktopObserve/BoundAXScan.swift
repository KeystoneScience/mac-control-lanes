import ApplicationServices
import MCLContracts
import MCLRouting
import os

extension BoundAXScan {
    static func native(snapshot: SemanticSnapshot, window: WindowDescriptor, exact: AXUIElement, surface: DesktopSurface,
                       references: [AXUIElement: String]) -> BoundAXScan {
        let captured = OSAllocatedUnfairLock(uncheckedState: (exact, Dictionary(uniqueKeysWithValues: references.map { ($1, $0) })))
        let nodes = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.ref, $0) })
        return BoundAXScan(snapshot: snapshot) { node in
            try captured.withLockUnchecked { state in
                let (exact, elements) = state
                let query = AXQuery(), tree = NativeAXTree(query: query, pid: window.process.pid)
                guard let result = elements[node.ref] else { throw staleEvidence() }
                if surface != .menu {
                    guard try ExactAX.windows(window.process.pid, query: query)[window.windowID] == exact else {
                        throw staleEvidence()
                    }
                }
                var current = node
                var visited = Set<String>()
                while visited.insert(current.ref).inserted, let candidate = elements[current.ref] {
                    let kind = try tree.kind(candidate)
                    let protected = try AppRoutingRegistry().isProtectedSurface(
                        bundleID: window.process.bundleID, role: kind.role, subrole: kind.subrole,
                        windowTitle: kind.isPanel ? tree.panelTitle(candidate) : window.title)
                    guard !kind.isSecure && !protected else {
                        throw MCLError(code: .secureTextField, message: "Accessibility element or ancestor became protected.")
                    }
                    guard kind.role == current.role, kind.subrole == current.subrole else { throw staleEvidence() }
                    if let parentRef = current.parentRef {
                        guard let parent = nodes[parentRef], !parent.secure, let expected = elements[parentRef],
                              let raw = try query.attributes(candidate, ["AXParent"])[0], CFGetTypeID(raw) == AXUIElementGetTypeID(),
                              CFEqual(raw, expected) else { throw staleEvidence() }
                        current = parent
                    } else {
                        if surface == .menu {
                            let app = AXUIElementCreateApplication(window.process.pid)
                            guard let raw = try query.attributes(app, ["AXMenuBar"])[0],
                                CFGetTypeID(raw) == AXUIElementGetTypeID(), CFEqual(raw, candidate)
                            else { throw staleEvidence() }
                            return result
                        }
                        if result != exact, let claimed = try query.related(result, "AXWindow", pid: window.process.pid), claimed != exact && claimed != candidate { throw staleEvidence() }
                        if candidate != exact {
                            guard surface == .dialog, kind.isDialog else { throw staleEvidence() }
                            let count = try query.count(exact, "AXSheets")
                            if count == 0 {
                                guard try AXScanner().directDialog(tree, of: exact).root == candidate else { throw staleEvidence() }
                            } else {
                                guard count == 1, try query.page(exact, "AXSheets", 0, 1).first == candidate else { throw staleEvidence() }
                            }
                            let windowKind = try tree.kind(exact)
                            guard !windowKind.isSecure && !AppRoutingRegistry().isProtectedSurface(
                                bundleID: window.process.bundleID, role: windowKind.role, subrole: windowKind.subrole, windowTitle: window.title) else {
                                throw MCLError(code: .protectedSurface, message: "Owning window became protected.")
                            }
                        }
                        return result
                    }
                }
                throw staleEvidence()
            }
        }
    }
}

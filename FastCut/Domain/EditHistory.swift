import CoreMedia
import Foundation

public struct EditSnapshot: Equatable, Sendable {
    public let segments: [VideoSegment]
    public let markA: CMTime?
    public let markB: CMTime?
    public let actionDescription: String

    public init(session: EditSession, actionDescription: String) {
        self.segments = session.segments
        self.markA = session.markA
        self.markB = session.markB
        self.actionDescription = actionDescription
    }
}

public struct EditHistory: Sendable {
    public let maxDepth: Int
    public private(set) var undoStack: [EditSnapshot] = []
    public private(set) var redoStack: [EditSnapshot] = []

    public init(maxDepth: Int = 100) {
        self.maxDepth = max(1, maxDepth)
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public var nextUndoDescription: String? { undoStack.last?.actionDescription }
    public var nextRedoDescription: String? { redoStack.last?.actionDescription }

    public mutating func record(previousSession: EditSession, actionDescription: String) {
        undoStack.append(EditSnapshot(session: previousSession, actionDescription: actionDescription))
        if undoStack.count > maxDepth {
            undoStack.removeFirst(undoStack.count - maxDepth)
        }
        redoStack.removeAll()
    }

    @discardableResult
    public mutating func undo(currentSession: inout EditSession) -> String? {
        guard let snapshot = undoStack.popLast() else { return nil }
        redoStack.append(EditSnapshot(session: currentSession, actionDescription: snapshot.actionDescription))
        currentSession.segments = snapshot.segments
        currentSession.markA = snapshot.markA
        currentSession.markB = snapshot.markB
        return snapshot.actionDescription
    }

    @discardableResult
    public mutating func redo(currentSession: inout EditSession) -> String? {
        guard let snapshot = redoStack.popLast() else { return nil }
        undoStack.append(EditSnapshot(session: currentSession, actionDescription: snapshot.actionDescription))
        currentSession.segments = snapshot.segments
        currentSession.markA = snapshot.markA
        currentSession.markB = snapshot.markB
        return snapshot.actionDescription
    }

    public mutating func clear() {
        undoStack.removeAll()
        redoStack.removeAll()
    }
}

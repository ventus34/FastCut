import CoreMedia
import Foundation

public struct EditSnapshot: Equatable, Sendable {
    public let segments: [VideoSegment]
    public let segmentOrder: [UUID]?
    public let markA: CMTime?
    public let markB: CMTime?
    public let rotationDeltaDegrees: Int
    public let stripMetadata: Bool
    public let actionDescription: String
    private let sourceRange: CMTimeRange
    private let hasEdits: Bool

    public init(session: EditSession, actionDescription: String) {
        self.segments = session.segments
        self.segmentOrder = session.segmentOrder
        self.markA = session.markA
        self.markB = session.markB
        self.rotationDeltaDegrees = session.rotationDeltaDegrees
        self.stripMetadata = session.stripMetadata
        self.actionDescription = actionDescription
        self.sourceRange = session.sourceRange
        self.hasEdits = session.hasEdits
    }

    fileprivate func restore(in session: inout EditSession) {
        if CMTimeRangeEqual(sourceRange, session.sourceRange) {
            session.segments = segments
            session.segmentOrder = segmentOrder
        } else if hasEdits {
            session.segments = EditSession.normalize(segments, within: session.sourceRange, mergeAdjacent: false)
            session.segmentOrder = segmentOrder
        } else if session.duration > .zero {
            session.segments = [VideoSegment(sourceRange: session.sourceRange)]
            session.segmentOrder = nil
        } else {
            session.segments = []
            session.segmentOrder = nil
        }
        session.markA = markA?.clamped(to: session.sourceRange)
        session.markB = markB?.clamped(to: session.sourceRange)
        session.rotationDeltaDegrees = rotationDeltaDegrees
        session.stripMetadata = stripMetadata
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
        snapshot.restore(in: &currentSession)
        return snapshot.actionDescription
    }

    @discardableResult
    public mutating func redo(currentSession: inout EditSession) -> String? {
        guard let snapshot = redoStack.popLast() else { return nil }
        undoStack.append(EditSnapshot(session: currentSession, actionDescription: snapshot.actionDescription))
        snapshot.restore(in: &currentSession)
        return snapshot.actionDescription
    }

    public mutating func clear() {
        undoStack.removeAll()
        redoStack.removeAll()
    }
}

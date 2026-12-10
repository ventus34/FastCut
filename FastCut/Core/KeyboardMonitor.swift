import AppKit

@MainActor
public final class KeyboardMonitor {
    public struct Actions {
        public let togglePlayPause: () -> Void
        public let toggleSkipRemoved: () -> Void
        public let previousFrame: () -> Void
        public let nextFrame: () -> Void
        public let jumpBackward: () -> Void
        public let jumpForward: () -> Void
        public let previousKeyframe: () -> Void
        public let nextKeyframe: () -> Void
        public let markA: () -> Void
        public let markB: () -> Void
        public let removeSelection: () -> Void
        public let keepOnlySelection: () -> Void
        public let clearSelection: () -> Void
        public let undo: () -> Void
        public let redo: () -> Void
        public let openExport: () -> Void
        public let openFile: () -> Void
        public let openMerge: () -> Void
        public let jumpStart: () -> Void
        public let jumpEnd: () -> Void
        public let zoomIn: () -> Void
        public let zoomOut: () -> Void
        public let resetZoom: () -> Void
        public let toggleShortcuts: () -> Void
        public let toggleFullScreen: () -> Void
        public let shouldIgnoreEvents: () -> Bool

        public init(
            togglePlayPause: @escaping () -> Void,
            toggleSkipRemoved: @escaping () -> Void = {},
            previousFrame: @escaping () -> Void,
            nextFrame: @escaping () -> Void,
            jumpBackward: @escaping () -> Void,
            jumpForward: @escaping () -> Void,
            previousKeyframe: @escaping () -> Void,
            nextKeyframe: @escaping () -> Void,
            markA: @escaping () -> Void,
            markB: @escaping () -> Void,
            removeSelection: @escaping () -> Void,
            keepOnlySelection: @escaping () -> Void,
            clearSelection: @escaping () -> Void,
            undo: @escaping () -> Void,
            redo: @escaping () -> Void,
            openExport: @escaping () -> Void,
            openFile: @escaping () -> Void,
            openMerge: @escaping () -> Void = {},
            jumpStart: @escaping () -> Void,
            jumpEnd: @escaping () -> Void,
            zoomIn: @escaping () -> Void = {},
            zoomOut: @escaping () -> Void = {},
            resetZoom: @escaping () -> Void = {},
            toggleShortcuts: @escaping () -> Void = {},
            toggleFullScreen: @escaping () -> Void,
            shouldIgnoreEvents: @escaping () -> Bool = { false }
        ) {
            self.togglePlayPause = togglePlayPause
            self.toggleSkipRemoved = toggleSkipRemoved
            self.previousFrame = previousFrame
            self.nextFrame = nextFrame
            self.jumpBackward = jumpBackward
            self.jumpForward = jumpForward
            self.previousKeyframe = previousKeyframe
            self.nextKeyframe = nextKeyframe
            self.markA = markA
            self.markB = markB
            self.removeSelection = removeSelection
            self.keepOnlySelection = keepOnlySelection
            self.clearSelection = clearSelection
            self.undo = undo
            self.redo = redo
            self.openExport = openExport
            self.openFile = openFile
            self.openMerge = openMerge
            self.jumpStart = jumpStart
            self.jumpEnd = jumpEnd
            self.zoomIn = zoomIn
            self.zoomOut = zoomOut
            self.resetZoom = resetZoom
            self.toggleShortcuts = toggleShortcuts
            self.toggleFullScreen = toggleFullScreen
            self.shouldIgnoreEvents = shouldIgnoreEvents
        }
    }

    private let actions: Actions
    private nonisolated(unsafe) var monitor: Any?

    public init(actions: Actions) {
        self.actions = actions
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    public func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyEvent(event)
        }
    }

    public func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        if NSApp.modalWindow != nil || event.window?.sheets.isEmpty == false {
            return event
        }

        if actions.shouldIgnoreEvents()
            || event.window?.firstResponder is NSTextView
            || event.window?.firstResponder is NSTextField {
            return event
        }

        let relevantModifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        if relevantModifiers == .command {
            let key = event.charactersIgnoringModifiers?.lowercased()
            switch key {
            case "z":
                if !event.isARepeat { actions.undo() }
                return nil
            case "s":
                if !event.isARepeat { actions.openExport() }
                return nil
            case "o":
                if !event.isARepeat { actions.openFile() }
                return nil
            case "=", "+":
                actions.zoomIn()
                return nil
            case "-":
                actions.zoomOut()
                return nil
            case "0":
                if !event.isARepeat { actions.resetZoom() }
                return nil
            case "/":
                if !event.isARepeat { actions.toggleShortcuts() }
                return nil
            default:
                return event
            }
        }

        if relevantModifiers == [.command, .shift] {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "z" {
                if !event.isARepeat { actions.redo() }
                return nil
            }
            if key == "m" {
                if !event.isARepeat { actions.openMerge() }
                return nil
            }
            return event
        }

        if relevantModifiers == .shift {
            if event.characters == "?" {
                if !event.isARepeat { actions.toggleShortcuts() }
                return nil
            }
            switch event.keyCode {
            case 123: // Shift + Left Arrow
                actions.jumpBackward()
                return nil
            case 124: // Shift + Right Arrow
                actions.jumpForward()
                return nil
            default:
                return event
            }
        }

        guard relevantModifiers.isEmpty else {
            return event
        }

        switch event.keyCode {
        case 49: // Space
            if !event.isARepeat { actions.togglePlayPause() }
            return nil
        case 123: // Left Arrow
            actions.previousFrame()
            return nil
        case 124: // Right Arrow
            actions.nextFrame()
            return nil
        case 126: // Up Arrow
            actions.previousKeyframe()
            return nil
        case 125: // Down Arrow
            actions.nextKeyframe()
            return nil
        case 115: // Home
            if !event.isARepeat { actions.jumpStart() }
            return nil
        case 119: // End
            if !event.isARepeat { actions.jumpEnd() }
            return nil
        case 51, 117: // Backspace / Forward Delete
            if !event.isARepeat { actions.removeSelection() }
            return nil
        case 53: // Escape
            if !event.isARepeat { actions.clearSelection() }
            return nil
        default:
            break
        }

        guard let character = event.charactersIgnoringModifiers?.lowercased() else {
            return event
        }

        switch character {
        case "a":
            if !event.isARepeat { actions.markA() }
            return nil
        case "b":
            if !event.isARepeat { actions.markB() }
            return nil
        case "d":
            if !event.isARepeat { actions.removeSelection() }
            return nil
        case "k":
            if !event.isARepeat { actions.keepOnlySelection() }
            return nil
        case "p":
            if !event.isARepeat { actions.toggleSkipRemoved() }
            return nil
        case "f":
            if !event.isARepeat { actions.toggleFullScreen() }
            return nil
        case "?":
            if !event.isARepeat { actions.toggleShortcuts() }
            return nil
        default:
            return event
        }
    }
}

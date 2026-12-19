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
        public let jumpShortBackward: () -> Void
        public let jumpShortForward: () -> Void
        public let jumpLongBackward: () -> Void
        public let jumpLongForward: () -> Void
        public let previousKeyframe: () -> Void
        public let nextKeyframe: () -> Void
        public let markA: () -> Void
        public let markB: () -> Void
        public let trimStartToPlayhead: () -> Void
        public let trimEndToPlayhead: () -> Void
        public let splitAtPlayhead: () -> Void
        public let toggleSegmentAtPlayhead: () -> Void
        public let invertSelection: () -> Void
        public let removeSelection: () -> Void
        public let keepSelection: () -> Void
        public let clearSelection: () -> Void
        public let undo: () -> Void
        public let redo: () -> Void
        public let openExport: () -> Void
        public let quickExport: () -> Void
        public let openProject: () -> Void
        public let saveProject: () -> Void
        public let saveProjectAs: () -> Void
        public let exportSnapshot: () -> Void
        public let openFile: () -> Void
        public let openFolder: () -> Void
        public let toggleClipsSidebar: () -> Void
        public let previousClip: () -> Void
        public let nextClip: () -> Void
        public let toggleClipIncluded: () -> Void
        public let moveClipEarlier: () -> Void
        public let moveClipLater: () -> Void
        public let openMerge: () -> Void
        public let jumpStart: () -> Void
        public let jumpEnd: () -> Void
        public let focusTimecodeJump: () -> Void
        public let zoomIn: () -> Void
        public let zoomOut: () -> Void
        public let resetZoom: () -> Void
        public let toggleMute: () -> Void
        public let toggleSnapToKeyframes: () -> Void
        public let decreasePlaybackRate: () -> Void
        public let increasePlaybackRate: () -> Void
        public let rotateClockwise: () -> Void
        public let rotateCounterClockwise: () -> Void
        public let toggleStoryboard: () -> Void
        public let moveSelectedSegmentEarlier: () -> Void
        public let moveSelectedSegmentLater: () -> Void
        public let openBatch: () -> Void
        public let toggleShortcuts: () -> Void
        public let toggleFullScreen: () -> Void
        public let shouldIgnoreEvents: () -> Bool
        public let shouldPassThroughStoryboardKeys: () -> Bool

        public init(
            togglePlayPause: @escaping () -> Void,
            toggleSkipRemoved: @escaping () -> Void = {},
            previousFrame: @escaping () -> Void,
            nextFrame: @escaping () -> Void,
            jumpBackward: @escaping () -> Void,
            jumpForward: @escaping () -> Void,
            jumpShortBackward: @escaping () -> Void = {},
            jumpShortForward: @escaping () -> Void = {},
            jumpLongBackward: @escaping () -> Void = {},
            jumpLongForward: @escaping () -> Void = {},
            previousKeyframe: @escaping () -> Void,
            nextKeyframe: @escaping () -> Void,
            markA: @escaping () -> Void,
            markB: @escaping () -> Void,
            trimStartToPlayhead: @escaping () -> Void = {},
            trimEndToPlayhead: @escaping () -> Void = {},
            splitAtPlayhead: @escaping () -> Void = {},
            toggleSegmentAtPlayhead: @escaping () -> Void = {},
            invertSelection: @escaping () -> Void = {},
            removeSelection: @escaping () -> Void,
            keepSelection: @escaping () -> Void,
            clearSelection: @escaping () -> Void,
            undo: @escaping () -> Void,
            redo: @escaping () -> Void,
            openExport: @escaping () -> Void,
            quickExport: @escaping () -> Void = {},
            openProject: @escaping () -> Void = {},
            saveProject: @escaping () -> Void = {},
            saveProjectAs: @escaping () -> Void = {},
            exportSnapshot: @escaping () -> Void = {},
            openFile: @escaping () -> Void,
            openFolder: @escaping () -> Void = {},
            toggleClipsSidebar: @escaping () -> Void = {},
            previousClip: @escaping () -> Void = {},
            nextClip: @escaping () -> Void = {},
            toggleClipIncluded: @escaping () -> Void = {},
            moveClipEarlier: @escaping () -> Void = {},
            moveClipLater: @escaping () -> Void = {},
            openMerge: @escaping () -> Void = {},
            jumpStart: @escaping () -> Void,
            jumpEnd: @escaping () -> Void,
            focusTimecodeJump: @escaping () -> Void = {},
            zoomIn: @escaping () -> Void = {},
            zoomOut: @escaping () -> Void = {},
            resetZoom: @escaping () -> Void = {},
            toggleMute: @escaping () -> Void = {},
            toggleSnapToKeyframes: @escaping () -> Void = {},
            decreasePlaybackRate: @escaping () -> Void = {},
            increasePlaybackRate: @escaping () -> Void = {},
            rotateClockwise: @escaping () -> Void = {},
            rotateCounterClockwise: @escaping () -> Void = {},
            toggleStoryboard: @escaping () -> Void = {},
            moveSelectedSegmentEarlier: @escaping () -> Void = {},
            moveSelectedSegmentLater: @escaping () -> Void = {},
            openBatch: @escaping () -> Void = {},
            toggleShortcuts: @escaping () -> Void = {},
            toggleFullScreen: @escaping () -> Void,
            shouldIgnoreEvents: @escaping () -> Bool = { false },
            shouldPassThroughStoryboardKeys: @escaping () -> Bool = { false }
        ) {
            self.togglePlayPause = togglePlayPause
            self.toggleSkipRemoved = toggleSkipRemoved
            self.previousFrame = previousFrame
            self.nextFrame = nextFrame
            self.jumpBackward = jumpBackward
            self.jumpForward = jumpForward
            self.jumpShortBackward = jumpShortBackward
            self.jumpShortForward = jumpShortForward
            self.jumpLongBackward = jumpLongBackward
            self.jumpLongForward = jumpLongForward
            self.previousKeyframe = previousKeyframe
            self.nextKeyframe = nextKeyframe
            self.markA = markA
            self.markB = markB
            self.trimStartToPlayhead = trimStartToPlayhead
            self.trimEndToPlayhead = trimEndToPlayhead
            self.splitAtPlayhead = splitAtPlayhead
            self.toggleSegmentAtPlayhead = toggleSegmentAtPlayhead
            self.invertSelection = invertSelection
            self.removeSelection = removeSelection
            self.keepSelection = keepSelection
            self.clearSelection = clearSelection
            self.undo = undo
            self.redo = redo
            self.openExport = openExport
            self.quickExport = quickExport
            self.openProject = openProject
            self.saveProject = saveProject
            self.saveProjectAs = saveProjectAs
            self.exportSnapshot = exportSnapshot
            self.openFile = openFile
            self.openFolder = openFolder
            self.toggleClipsSidebar = toggleClipsSidebar
            self.previousClip = previousClip
            self.nextClip = nextClip
            self.toggleClipIncluded = toggleClipIncluded
            self.moveClipEarlier = moveClipEarlier
            self.moveClipLater = moveClipLater
            self.openMerge = openMerge
            self.jumpStart = jumpStart
            self.jumpEnd = jumpEnd
            self.focusTimecodeJump = focusTimecodeJump
            self.zoomIn = zoomIn
            self.zoomOut = zoomOut
            self.resetZoom = resetZoom
            self.toggleMute = toggleMute
            self.toggleSnapToKeyframes = toggleSnapToKeyframes
            self.decreasePlaybackRate = decreasePlaybackRate
            self.increasePlaybackRate = increasePlaybackRate
            self.rotateClockwise = rotateClockwise
            self.rotateCounterClockwise = rotateCounterClockwise
            self.toggleStoryboard = toggleStoryboard
            self.moveSelectedSegmentEarlier = moveSelectedSegmentEarlier
            self.moveSelectedSegmentLater = moveSelectedSegmentLater
            self.openBatch = openBatch
            self.toggleShortcuts = toggleShortcuts
            self.toggleFullScreen = toggleFullScreen
            self.shouldIgnoreEvents = shouldIgnoreEvents
            self.shouldPassThroughStoryboardKeys = shouldPassThroughStoryboardKeys
        }
    }

    public weak var targetWindow: NSWindow?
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
        if let targetWindow, event.window !== targetWindow {
            return event
        }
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
            case "1":
                if !event.isARepeat { actions.toggleClipsSidebar() }
                return nil
            case "g":
                if !event.isARepeat { actions.focusTimecodeJump() }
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
            case "b":
                if !event.isARepeat { actions.toggleStoryboard() }
                return nil
            case "[":
                if !event.isARepeat { actions.moveSelectedSegmentEarlier() }
                return nil
            case "]":
                if !event.isARepeat { actions.moveSelectedSegmentLater() }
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
            switch key {
            case "z":
                if !event.isARepeat { actions.redo() }
                return nil
            case "m":
                if !event.isARepeat { actions.openMerge() }
                return nil
            case "s":
                if !event.isARepeat { actions.quickExport() }
                return nil
            case "e":
                if !event.isARepeat { actions.exportSnapshot() }
                return nil
            case "b":
                if !event.isARepeat { actions.openBatch() }
                return nil
            case "o":
                if !event.isARepeat { actions.openFolder() }
                return nil
            default:
                return event
            }
        }

        if relevantModifiers == [.command, .option] {
            let key = event.charactersIgnoringModifiers?.lowercased()
            switch key {
            case "o":
                if !event.isARepeat { actions.openProject() }
                return nil
            case "s":
                if !event.isARepeat { actions.saveProject() }
                return nil
            default:
                break
            }
            switch event.keyCode {
            case 126: // Option + Command + Up Arrow
                if !event.isARepeat { actions.moveClipEarlier() }
                return nil
            case 125: // Option + Command + Down Arrow
                if !event.isARepeat { actions.moveClipLater() }
                return nil
            default:
                return event
            }
        }

        if relevantModifiers == [.command, .option, .shift] {
            let key = event.charactersIgnoringModifiers?.lowercased()
            switch key {
            case "s":
                if !event.isARepeat { actions.saveProjectAs() }
                return nil
            default:
                return event
            }
        }

        if relevantModifiers == .option {
            switch event.keyCode {
            case 123: // Option + Left Arrow
                actions.jumpShortBackward()
                return nil
            case 124: // Option + Right Arrow
                actions.jumpShortForward()
                return nil
            case 126: // Option + Up Arrow
                if !event.isARepeat { actions.previousClip() }
                return nil
            case 125: // Option + Down Arrow
                if !event.isARepeat { actions.nextClip() }
                return nil
            default:
                return event
            }
        }

        if relevantModifiers == [.shift, .option] {
            switch event.keyCode {
            case 123: // Shift + Option + Left Arrow
                actions.jumpLongBackward()
                return nil
            case 124: // Shift + Option + Right Arrow
                actions.jumpLongForward()
                return nil
            default:
                return event
            }
        }

        if relevantModifiers == .shift {
            if event.characters == "?" {
                if !event.isARepeat { actions.toggleShortcuts() }
                return nil
            }
            if event.charactersIgnoringModifiers?.lowercased() == "r" {
                if !event.isARepeat { actions.rotateCounterClockwise() }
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

        if actions.shouldPassThroughStoryboardKeys(),
           [49, 123, 124, 51, 117].contains(event.keyCode) {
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
        case "[":
            if !event.isARepeat { actions.trimStartToPlayhead() }
            return nil
        case "]":
            if !event.isARepeat { actions.trimEndToPlayhead() }
            return nil
        case "c":
            if !event.isARepeat { actions.splitAtPlayhead() }
            return nil
        case "x":
            if !event.isARepeat { actions.toggleSegmentAtPlayhead() }
            return nil
        case "i":
            if !event.isARepeat { actions.invertSelection() }
            return nil
        case "d":
            if !event.isARepeat { actions.removeSelection() }
            return nil
        case "k":
            if !event.isARepeat { actions.keepSelection() }
            return nil
        case "p":
            if !event.isARepeat { actions.toggleSkipRemoved() }
            return nil
        case "m":
            if !event.isARepeat { actions.toggleMute() }
            return nil
        case "s":
            if !event.isARepeat { actions.toggleSnapToKeyframes() }
            return nil
        case "j":
            if !event.isARepeat { actions.decreasePlaybackRate() }
            return nil
        case "l":
            if !event.isARepeat { actions.increasePlaybackRate() }
            return nil
        case "r":
            if !event.isARepeat { actions.rotateClockwise() }
            return nil
        case "v":
            if !event.isARepeat { actions.toggleClipIncluded() }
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

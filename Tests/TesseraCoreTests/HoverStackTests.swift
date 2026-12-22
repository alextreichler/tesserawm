import Testing
@testable import TesseraCore

@Suite struct HoverStackTests {
    let left = Rect(x: 0, y: 0, w: 500, h: 1000)
    let right = Rect(x: 510, y: 0, w: 500, h: 1000)
    let dialog = Rect(x: 600, y: 300, w: 300, h: 200)

    @Test func dialogOverTheHoveredWindowStays() {
        #expect(HoverStack.wouldBury([.init(dialog, .keepOnTop), .init(right, .comesForward)]))
    }

    @Test func dialogElsewhereDoesNotMatter() {
        #expect(!HoverStack.wouldBury([.init(dialog, .keepOnTop), .init(left, .comesForward)]))
    }

    @Test func anotherWindowOfTheSameAppCountsToo() {
        #expect(HoverStack.wouldBury([.init(dialog, .keepOnTop), .init(left, .comesForward), .init(right, .comesForward)]))
    }

    @Test func dialogAlreadyBehindDoesNotBlock() {
        #expect(!HoverStack.wouldBury([.init(right, .comesForward), .init(dialog, .keepOnTop)]))
    }
}

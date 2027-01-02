import Testing
@testable import MySynologyPhotos

/// Exercises the pure click/shift/cmd/select-all transitions behind the
/// grid's multi-select, independent of any `NSCollectionView`. This is the
/// model future delete/album actions read, so its behavior on each gesture
/// must match Finder/Photos exactly.
@MainActor
struct PhotoSelectionModelTests {
    @Test func startsEmpty() {
        let model = PhotoSelectionModel()
        #expect(model.isEmpty)
        #expect(model.count == 0)
        #expect(model.anchor == nil)
    }

    @Test func plainClickReplacesSelectionAndMovesAnchor() {
        let model = PhotoSelectionModel()
        model.click(5)
        #expect(model.selected == [5])
        #expect(model.anchor == 5)

        model.click(9)
        #expect(model.selected == [9])
        #expect(model.anchor == 9)
    }

    @Test func cmdToggleAddsWithoutClearingRestAndDoesNotMoveAnchor() {
        let model = PhotoSelectionModel()
        model.click(3)
        model.toggle(7)
        #expect(model.selected == [3, 7])
        // Anchor stays at the last plain click, not the toggle target.
        #expect(model.anchor == 3)
    }

    @Test func cmdToggleOnSelectedIndexRemovesOnlyThatIndex() {
        let model = PhotoSelectionModel()
        model.click(3)
        model.toggle(7)
        model.toggle(3)
        #expect(model.selected == [7])
    }

    @Test func shiftClickSelectsInclusiveRangeFromAnchor() {
        let model = PhotoSelectionModel()
        model.click(2)
        model.shiftClick(6)
        #expect(model.selected == Set(2...6))
    }

    @Test func shiftClickWorksBackwardsFromAnchor() {
        let model = PhotoSelectionModel()
        model.click(8)
        model.shiftClick(4)
        #expect(model.selected == Set(4...8))
    }

    @Test func secondShiftClickRerangesFromSameAnchorRatherThanExtending() {
        let model = PhotoSelectionModel()
        model.click(2)
        model.shiftClick(6)
        model.shiftClick(3)
        // Re-ranges from the anchor (2) to the new index (3), not extended
        // to include 6 as well.
        #expect(model.selected == Set(2...3))
    }

    @Test func shiftClickWithNoAnchorBehavesLikePlainClick() {
        let model = PhotoSelectionModel()
        model.shiftClick(4)
        #expect(model.selected == [4])
        #expect(model.anchor == 4)
    }

    @Test func toggleAfterShiftRangeDoesNotMoveAnchor() {
        let model = PhotoSelectionModel()
        model.click(2)
        model.shiftClick(6)
        model.toggle(6)
        #expect(model.anchor == 2)
    }

    @Test func selectAllSelectsEveryIndexInRangeAndMovesAnchorToEnd() {
        let model = PhotoSelectionModel()
        model.selectAll(count: 5)
        #expect(model.selected == Set(0..<5))
        #expect(model.anchor == 4)
    }

    @Test func selectAllWithZeroCountClearsSelectionAndAnchor() {
        let model = PhotoSelectionModel()
        model.click(2)
        model.selectAll(count: 0)
        #expect(model.isEmpty)
        #expect(model.anchor == nil)
    }

    @Test func clearEmptiesSelectionButKeepsAnchor() {
        let model = PhotoSelectionModel()
        model.click(4)
        model.toggle(6)
        model.clear()
        #expect(model.isEmpty)
        #expect(model.anchor == 4)
    }

    /// Photo 500 of the library is no start for a range in an album.
    @Test func aShiftClickInAnotherListStartsThere() {
        let model = PhotoSelectionModel()
        model.click(500)
        model.reset()
        #expect(model.isEmpty)
        model.shiftClick(3)
        #expect(model.selected == [3])
        #expect(model.anchor == 3)
    }

    @Test func isSelectedReflectsCurrentSet() {
        let model = PhotoSelectionModel()
        model.click(1)
        model.toggle(3)
        #expect(model.isSelected(1))
        #expect(model.isSelected(3))
        #expect(!model.isSelected(2))
    }

    @Test func sortedIndicesIsDeterministicRegardlessOfInsertionOrder() {
        let model = PhotoSelectionModel()
        model.click(9)
        model.toggle(2)
        model.toggle(5)
        #expect(model.sortedIndices == [2, 5, 9])
    }

    // MARK: Shift+arrow extension (the same shiftClick calls handleKey makes
    // for `.extendNext`/`.extendPrevious`/`.extendUp`/`.extendDown`, driven
    // here with the exact indices `GridNavigation.target` would compute for
    // a Shift+Right/Shift+Left sequence starting from anchor 4).

    @Test func shiftRightFromAnchorExtendsByOne() {
        let model = PhotoSelectionModel()
        model.click(4)
        model.shiftClick(5) // Shift+Right target
        #expect(model.selected == Set(4...5))
        #expect(model.anchor == 4)
    }

    @Test func secondShiftRightExtendsFurther() {
        let model = PhotoSelectionModel()
        model.click(4)
        model.shiftClick(5)
        model.shiftClick(6) // second Shift+Right target
        #expect(model.selected == Set(4...6))
        #expect(model.anchor == 4)
    }

    @Test func shiftLeftBackTowardTheAnchorContractsTheRange() {
        let model = PhotoSelectionModel()
        model.click(4)
        model.shiftClick(5)
        model.shiftClick(6)
        model.shiftClick(5) // Shift+Left target: back off by one
        #expect(model.selected == Set(4...5))
        #expect(model.anchor == 4)
    }

    @Test func shiftLeftPastTheAnchorFlipsTheRangeToTheOtherSide() {
        let model = PhotoSelectionModel()
        model.click(4)
        model.shiftClick(5)
        model.shiftClick(6)
        model.shiftClick(3) // Shift+Left three times past the anchor
        #expect(model.selected == Set(3...4))
        #expect(model.anchor == 4)
    }

    @Test func shiftArrowExtensionFromAFreshAnchorInEitherDirection() {
        let model = PhotoSelectionModel()
        model.click(10)
        model.shiftClick(9) // Shift+Left target
        #expect(model.selected == Set(9...10))
        model.shiftClick(11) // Shift+Right re-ranges to the other side
        #expect(model.selected == Set(10...11))
        #expect(model.anchor == 10)
    }

    /// A plain click after Select All: AppKit reports all the others.
    @Test func deselectingNearlyEverythingIsQuick() {
        let m = PhotoSelectionModel()
        m.identify = { Int64($0) }
        m.selectAll(count: 20_000)
        let took = ContinuousClock().measure { m.deselect(Array(1..<20_000)) }
        #expect(m.selected == [0])
        #expect(m.shown == [0: 0])
        #expect(took < .seconds(1))
    }

    @Test func addKeepsWhatIsSelected() {
        let m = PhotoSelectionModel()
        var ids: [Int: Int64] = [1: 10, 2: 20]
        m.identify = { ids[$0] }
        m.click(1)
        ids = [1: 99, 2: 20]
        m.add(1)
        m.add(2)
        #expect(m.selected == [1, 2])
        #expect(m.shown == [1: 10, 2: 20], "the first one stays as the user saw it")
    }

    /// Escape clears the selection and keeps the anchor for the arrow keys.
    @Test func theAnchorIsFollowedAlsoWhenItIsNotSelected() {
        let m = PhotoSelectionModel()
        m.identify = { Int64($0) + 100 }
        m.click(5)
        m.clear()
        m.follow { $0 == 105 ? 7 : nil }
        #expect(m.anchor == 7)
        m.follow { _ in nil }
        #expect(m.anchor == nil)
    }
}

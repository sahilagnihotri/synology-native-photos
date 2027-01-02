import Foundation
import Observation

/// Multi-select state for the photo grid, kept as pure index-set logic with
/// no AppKit dependency so the click/shift/cmd transitions are directly
/// testable and so future delete/album actions have a clean model to read
/// (per the design brief) rather than reaching into `NSCollectionView`'s own
/// selection set.
///
/// Indices are absolute row positions in the grid's current single section,
/// matching what `PhotoGridController`/`WindowedDataSource` already use
/// elsewhere. `anchor` is the last plain (non-modified) click, the reference
/// point shift-click range-selects from, mirroring Finder/Photos: clicking
/// once sets both the anchor and the selection to that one row; a later
/// shift-click selects the whole range between the anchor and the new row,
/// regardless of how many plain or cmd-clicks happened in between (the
/// anchor only moves on a plain click, never on cmd-toggle or shift-range).
@MainActor
@Observable
final class PhotoSelectionModel {
    private(set) var selected: Set<Int> = []
    private(set) var anchor: Int?
    /// The photo at the anchor. The anchor place need not be selected.
    @ObservationIgnored private var anchorId: Int64?
    /// The id of the photo at a place, or nil when it is not known.
    @ObservationIgnored var identify: ((Int) -> Int64?)?
    /// What the user saw at each selected place when they selected it. A list
    /// can load again under the old pictures, and then another photo sits there.
    @ObservationIgnored private(set) var shown: [Int: Int64] = [:]

    init() {}

    /// `kept` places stay as the user saw them, the others are looked at now.
    private func set(_ items: Set<Int>, keeping kept: Set<Int> = []) {
        if let identify {
            var next: [Int: Int64] = [:]
            for index in items {
                if let id = kept.contains(index) ? shown[index] : identify(index) { next[index] = id }
            }
            shown = next
        }
        selected = items
    }

    var count: Int { selected.count }
    var isEmpty: Bool { selected.isEmpty }

    func isSelected(_ index: Int) -> Bool { selected.contains(index) }

    /// Plain click: selects exactly `index`, replacing any previous
    /// selection, and moves the anchor to it.
    func click(_ index: Int) {
        set([index])
        setAnchor(index)
    }

    private func setAnchor(_ index: Int?) {
        anchor = index
        anchorId = index.flatMap { identify?($0) }
    }

    /// Cmd-click: toggles `index` in/out of the selection without touching
    /// the rest. Per Finder/Photos convention, the anchor does not move (a
    /// following shift-click still ranges from the last plain click, not
    /// from this toggle).
    func toggle(_ index: Int) {
        if selected.contains(index) { deselect([index]) } else { add(index) }
    }

    /// In place: after Select All there can be 100,000 of them, and AppKit
    /// reports nearly all as deselected after one plain click.
    func deselect(_ indices: [Int]) {
        selected.subtract(indices)
        for index in indices { shown[index] = nil }
    }

    /// Adds one place and keeps the others.
    func add(_ index: Int) {
        guard selected.insert(index).inserted else { return }
        if let id = identify?(index) { shown[index] = id }
    }

    /// Shift-click: selects every index between the anchor and `index`
    /// inclusive, replacing the previous selection (matching Finder/Photos:
    /// a second shift-click re-ranges from the same anchor, it does not
    /// extend an already-extended range). If there is no anchor yet (first
    /// click in a fresh selection was itself a shift-click), this behaves
    /// like a plain click and sets the anchor.
    func shiftClick(_ index: Int) {
        guard let anchor else {
            click(index)
            return
        }
        let range = anchor <= index ? anchor...index : index...anchor
        set(Set(range), keeping: selected.subtracting([index]))
    }

    /// Cmd-A: selects every index in `0..<count`. The anchor moves to the
    /// last index so a following shift-click ranges from the end, matching
    /// how Photos behaves after Select All.
    func selectAll(count: Int) {
        guard count > 0 else {
            set([])
            setAnchor(nil)
            return
        }
        set(Set(0..<count))
        setAnchor(count - 1)
    }

    /// Clears the selection (e.g. Escape, or a click on empty space).
    /// Leaves the anchor as-is: Escape is a common Photos/Finder undo-ish
    /// gesture, and clearing the anchor too would make a follow-up
    /// shift-click behave like a fresh plain click instead of resuming from
    /// where the user last was.
    func clear() {
        set([])
    }

    /// The grid shows another list now. The anchor was a place in the old one,
    /// and a Shift click would select from there to a photo of the new one.
    func reset() {
        clear()
        setAnchor(nil)
    }

    /// True when it is known which photo each selected place stands for. Select
    /// All also takes the ones that are not loaded, and those cannot be followed
    /// to a new place before `identifyRest()`.
    var isAllShown: Bool { shown.count == selected.count }

    /// Looks again at the places whose photo was not known.
    func identifyRest() {
        guard let identify, !isAllShown else { return }
        for index in selected where shown[index] == nil { shown[index] = identify(index) }
    }

    /// The list changed under the selection: follows each photo to its new
    /// place and leaves out the ones that are gone.
    func follow(_ place: (Int64) -> Int?) {
        var next: [Int: Int64] = [:]
        for id in shown.values { if let now = place(id) { next[now] = id } }
        shown = next
        selected = Set(next.keys)
        anchor = anchorId.flatMap(place)
        if anchor == nil { anchorId = nil }
    }

    /// A stable, sorted view of the current selection, for callers (the
    /// toolbar count, keyboard navigation) that need a deterministic order
    /// rather than the set's arbitrary iteration order.
    var sortedIndices: [Int] { selected.sorted() }
}

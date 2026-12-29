import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// Swatches, their names and their groups survive quitting, and data that can't be read is never lost.
@MainActor
@Suite struct SwatchStoreTests {
    private let defaults = TestDefaults.make("swatches")

    private func hexes(_ store: SwatchStore) -> [[String]] { store.groups.map { $0.swatches.map(\.color.hex) } }
    private func color(_ hex: String) -> RGBA { RGBA(hex: hex)! }

    /// A store with two groups: a, b, c and d, e.
    private func lettered() -> (store: SwatchStore, a: [SwatchItem], groups: [SwatchGroup.ID]) {
        let store = SwatchStore(defaults: defaults)
        store.deleteGroup(store.groups[0].id)
        let one = store.addGroup(name: "One")
        var items = ["0A0000", "0B0000", "0C0000"].map { store.add(color($0), name: String($0.prefix(2).suffix(1))) }
        let two = store.addGroup(name: "Two")
        items += ["0D0000", "0E0000"].map { store.add(color($0), name: String($0.prefix(2).suffix(1))) }
        return (store, items, [one.id, two.id])
    }

    private func names(_ store: SwatchStore) -> [String] { store.groups.map { "\($0.name): " + $0.swatches.map(\.name).joined() } }

    // MARK: Persistence

    @Test func everythingSurvivesASecondLaunch() {
        let (store, items, groups) = lettered()
        store.rename(items[0].id, to: "  Brand red ")
        store.renameGroup(groups[1], to: "Client")
        store.setExpanded(false, group: groups[0])
        store.move(items[4].id, to: groups[0], at: 0)
        store.delete(items[1].id)
        let again = SwatchStore(defaults: defaults)
        #expect(again.groups == store.groups)
        #expect(names(again) == ["One: EBrand redC", "Client: D"])
        #expect(again.groups.map(\.isExpanded) == [false, true])
    }

    @Test func aFirstLaunchHasTheDefaultsAndWritesNothing() {
        let store = SwatchStore(defaults: defaults)
        #expect(store.colors == AppModel.defaultSwatches)
        #expect(store.groups.map(\.name) == ["Defaults"])
        #expect(Set(store.groups[0].swatches.map(\.name)).count == 18)
        #expect(defaults.object(forKey: SwatchStore.storageKey) == nil)
        #expect(SwatchStore(defaults: defaults).groups == store.groups, "a default keeps its ID from launch to launch")
    }

    @Test func noSwatchesStaysNoSwatches() {
        let store = SwatchStore(defaults: defaults)
        store.deleteGroup(store.groups[0].id)
        #expect(SwatchStore(defaults: defaults).groups.isEmpty)
    }

    @Test func colorsOutsideTheUnitRangeSurviveExactly() throws {
        let store = SwatchStore(defaults: defaults)
        let wild = [RGBA(r: 1.7, g: -0.21, b: 0.1, a: 0.3), RGBA(r: 1234.567, g: .leastNormalMagnitude, b: -8), RGBA(r: .infinity, g: 0, b: 0)]
        wild.forEach { store.add($0) }
        #expect(SwatchStore(defaults: defaults).colors.suffix(3) == wild[...])
        // Not a number is no reason to stop saving.
        store.add(RGBA(r: .nan, g: 0, b: 0), name: "Broken")
        #expect(SwatchStore(defaults: defaults).groups[0].swatches.last?.name == "Broken")
    }

    // MARK: Data that can't be read

    @Test(arguments: ["not JSON", #"{"groups": 3}"#, #"{"groups": [1, null, "x"]}"#], [true, false])
    func unreadableDataIsKeptAside(_ text: String, asData: Bool) throws {
        let stored: NSObject = asData ? Data(text.utf8) as NSData : text as NSString
        defaults.set(stored, forKey: SwatchStore.storageKey)
        let store = SwatchStore(defaults: defaults)
        #expect(store.colors == AppModel.defaultSwatches)
        #expect(defaults.object(forKey: SwatchStore.storageKey) as? NSObject == stored, "reading changes nothing")
        store.add(.black, name: "Mine")
        #expect(defaults.array(forKey: SwatchStore.unreadableKey) as? [NSObject] == [stored])
        let again = SwatchStore(defaults: defaults)
        #expect(again.groups == store.groups)
        // A second accident doesn't replace what the first left.
        again.add(.white)
        defaults.set(Data("again".utf8), forKey: SwatchStore.storageKey)
        SwatchStore(defaults: defaults).add(.white)
        #expect(defaults.array(forKey: SwatchStore.unreadableKey) as? [NSObject] == [stored, Data("again".utf8) as NSObject])
    }

    @Test func aDamagedEntryDoesNotLoseTheRest() throws {
        let id = UUID()
        let json = """
        {"groups": [
          {"id": "\(id)", "name": "One", "isExpanded": false, "later": 1, "swatches": [
            {"id": "\(id)", "name": "A", "color": {"r": 1, "g": 0, "b": 0, "a": 1}},
            {"id": "\(UUID())", "name": "no color"},
            null,
            {"id": "\(UUID())", "name": "bad color", "color": {"r": "red", "g": 0, "b": 0, "a": 1}},
            {"id": "nonsense", "name": 7, "color": {"r": 0, "g": 1, "b": 0, "a": 1}}]},
          "not a group",
          {"swatches": [{"id": "\(id)", "name": "C", "color": {"r": 0, "g": 0, "b": 1, "a": 1}}]},
          {"id": "\(UUID())", "name": "Four", "isExpanded": true, "swatches": {}}]}
        """
        defaults.set(Data(json.utf8), forKey: SwatchStore.storageKey)
        let store = SwatchStore(defaults: defaults)
        #expect(hexes(store) == [["FF0000", "00FF00"], ["0000FF"], []])
        #expect(store.groups[0].swatches.map(\.name) == ["A", "#00FF00"])
        #expect(store.groups.map(\.name) == ["One", "Swatches", "Four"])
        #expect(store.groups.map(\.isExpanded) == [false, true, true])
        #expect(Set(store.groups.map(\.id) + store.groups.flatMap { $0.swatches.map(\.id) }).count == 6, "every entry can be told apart")
        store.add(.black)
        #expect(defaults.array(forKey: SwatchStore.unreadableKey) as? [Data] == [Data(json.utf8)], "what was dropped is still there")
        // What it wrote is whole again.
        SwatchStore(defaults: defaults).add(.black)
        #expect(defaults.array(forKey: SwatchStore.unreadableKey)?.count == 1)
    }

    // MARK: Order and groups

    @Test func movingCountsInTheListAsItStands() {
        let (store, items, groups) = lettered()
        func move(_ i: Int, _ g: Int, _ at: Int?) -> [String] { store.move(items[i].id, to: groups[g], at: at); return names(store) }
        #expect(move(0, 0, 2) == ["One: BAC", "Two: DE"])
        #expect(move(0, 0, 3) == ["One: BCA", "Two: DE"])
        #expect(move(0, 0, 0) == ["One: ABC", "Two: DE"])
        #expect(move(1, 1, 1) == ["One: AC", "Two: DBE"])
        #expect(move(0, 1, nil) == ["One: C", "Two: DBEA"])
        #expect(move(2, 1, 99) == ["One: ", "Two: DBEAC"])
        #expect(move(2, 0, -5) == ["One: C", "Two: DBEA"])
        #expect(SwatchStore(defaults: defaults).groups == store.groups)
    }

    @Test func whatChangesNothingSavesNothing() {
        let (store, items, groups) = lettered()
        defaults.removeObject(forKey: SwatchStore.storageKey)
        let before = store.groups
        store.move(items[1].id, to: groups[0], at: 1)
        store.move(items[1].id, to: groups[0], at: 2)
        store.move(items[1].id, to: UUID())
        store.move(UUID(), to: groups[0])
        store.rename(items[1].id, to: " \n ")
        store.rename(items[1].id, to: "B")
        store.renameGroup(groups[0], to: "")
        store.delete(UUID())
        store.deleteGroup(UUID())
        store.setExpanded(true, group: groups[0])
        store.colors = store.colors
        #expect(store.groups == before && defaults.object(forKey: SwatchStore.storageKey) == nil)
    }

    @Test func newGroupsGetTheirOwnNames() {
        let store = SwatchStore(defaults: defaults)
        #expect(store.addGroup().name == "Group 1")
        #expect(store.addGroup(name: "  ").name == "Group 2")
        #expect(store.add(color("123456")).name == "#123456")
        #expect(store.groups.map(\.swatches.count) == [18, 0, 1])
    }

    // MARK: Defaults

    @Test func restoringBringsBackOnlyWhatIsMissing() {
        let store = SwatchStore(defaults: defaults)
        let group = store.groups[0], red = group.swatches[6], orange = group.swatches[7], black = group.swatches[5]
        #expect(store.hasAllDefaults)
        store.rename(orange.id, to: "Sunset")
        let mine = store.add(color("123456"), name: "Mine")
        store.move(mine.id, to: group.id, at: 3)
        let own = store.addGroup(name: "Own")
        store.move(black.id, to: own.id)
        store.delete(red.id)
        store.delete(group.swatches[0].id)
        store.delete(group.swatches[17].id)
        #expect(!store.hasAllDefaults)
        store.setExpanded(false, group: group.id)
        store.restoreDefaults()
        #expect(store.hasAllDefaults)
        #expect(store.groups[0].swatches.map(\.name).prefix(8) == ["White", "15% Gray", "35% Gray", "Mine", "55% Gray", "75% Gray", "Red", "Sunset"])
        #expect(store.groups[0].swatches.last?.name == "Gray")
        #expect(store.groups[0].isExpanded, "what came back shows")
        #expect(store.groups[1].swatches.map(\.name) == ["Black"], "a default that was moved stays where it was put")
        #expect(SwatchStore(defaults: defaults).groups == store.groups)
    }

    @Test func restoringADeletedGroupLeavesTheOthersAlone() {
        let (store, _, _) = lettered()
        store.restoreDefaults()
        #expect(store.groups.map(\.name) == ["Defaults", "One", "Two"])
        #expect(store.groups[0] == SwatchStore.defaultGroup)
        #expect(names(store).suffix(2) == ["One: ABC", "Two: DE"])
    }

    /// The item in the panel's pull-down menu, which only a person can open.
    @Test func restoreDefaultsIsOfferedWhileOneIsMissing() throws {
        let store = SwatchStore(defaults: defaults)
        let item = HostedSwatches(RestoreDefaultSwatches(store: store), scrolls: false)
        defer { item.close() }
        #expect(item.control("Restore Defaults")?.isEnabled == false)
        #expect(item.control("Restore Defaults")?.help == "No default swatch is missing.")
        store.delete(store.groups[0].swatches[6].id)
        settleView(item.settle) { item.control("Restore Defaults")?.isEnabled == true }
        item.click("Restore Defaults")
        #expect(store.groups == [SwatchStore.defaultGroup])
    }

    // MARK: AppModel.swatches

    @Test func theAppsSwatchesReadAndWriteTheStore() {
        let app = AppModel(swatchDefaults: defaults)
        #expect(app.swatches == AppModel.defaultSwatches)
        app.swatches.append(color("123456"))
        #expect(app.swatchStore.groups[0].swatches.last?.name == "#123456")
        #expect(AppModel(swatchDefaults: defaults).swatches == AppModel.defaultSwatches + [color("123456")])
    }

    @Test func writingTheColorsKeepsNamesAndGroups() {
        let (store, items, groups) = lettered()
        store.colors.append(color("0F0000"))
        #expect(names(store) == ["One: ABC", "Two: DE#0F0000"])
        store.colors.remove(at: 5)
        store.colors.remove(at: 1)
        #expect(names(store) == ["One: AC", "Two: DE"])
        store.colors.insert(color("010000"), at: 1)
        #expect(names(store) == ["One: A#010000C", "Two: DE"])
        store.colors[2] = color("020000")
        #expect(names(store) == ["One: A#010000#020000", "Two: DE"], "a recolored swatch stays in its group")
        store.colors.swapAt(0, 4)
        #expect(names(store) == ["One: E#010000#020000", "Two: DA"])
        #expect(store.swatch(items[0].id)?.color == items[0].color, "a moved color is still the same swatch")
        store.colors = []
        #expect(store.groups.map(\.id) == groups && store.colors.isEmpty)
        store.colors = [.black, .white]
        #expect(store.groups.map(\.swatches.count) == [0, 2])
        store.deleteGroup(groups[0]); store.deleteGroup(groups[1])
        store.colors = [.black]
        #expect(store.groups.map(\.name) == ["Group 1"] && store.colors == [.black])
        #expect(SwatchStore(defaults: defaults).groups == store.groups)
    }

    @Test func anAppWithoutDefaultsKeepsItsSwatchesToItself() {
        let key = SwatchStore.storageKey, before = UserDefaults.standard.data(forKey: key)
        let app = AppModel()
        app.swatches.append(color("123456"))
        #expect(app.swatches.count == 19 && AppModel().swatches == AppModel.defaultSwatches)
        #expect(UserDefaults.standard.data(forKey: key) == before)
    }
}

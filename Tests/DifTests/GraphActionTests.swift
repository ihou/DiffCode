import XCTest
@testable import DifKit

/// The actions along the top of the Git graph (#84) work on what the list has picked: Pull brings those branches up,
/// Merge brings one of them into the current branch.
final class GraphActionTests: XCTestCase {
    private func ref(_ path: String, kind: GitRef.Kind = .local, head: Bool = false,
                     upstream: String? = nil, upstreamGone: Bool = false) -> GitRef {
        let namespace = kind == .local ? "heads" : kind == .remote ? "remotes" : "tags"
        return GitRef(name: "refs/\(namespace)/\(path)", shortName: path, kind: kind, target: "abc",
                      upstream: upstream, upstreamGone: upstreamGone, isHead: head, date: Date())
    }

    @MainActor
    func testPickedRefsFollowTheListAndLeaveOutWhatIsNotPicked() {
        let model = GitGraphModel()
        let main = ref("main", head: true, upstream: "origin/main")
        let feature = ref("feature", upstream: "origin/feature")
        let solo = ref("solo")
        model.refs = [main, feature, solo]
        // Rows are picked in whatever order: what comes back follows the list's own order.
        model.selectedBranchIDs = ["ref:refs/heads/solo", "ref:refs/heads/feature"]
        XCTAssertEqual(model.pickedRefs.map(\.shortName), ["feature", "solo"])
        model.selectedBranchIDs = []
        XCTAssertTrue(model.pickedRefs.isEmpty)
    }

    @MainActor
    func testPullTakesUpOnlyThePickedBranchesThatFollowARemoteOneElsewhere() {
        let model = GitGraphModel()
        let main = ref("main", head: true, upstream: "origin/main")
        let feature = ref("feature", upstream: "origin/feature")
        let solo = ref("solo")
        let gone = ref("gone", upstream: "origin/gone", upstreamGone: true)
        model.refs = [main, feature, solo, gone]
        model.selectedBranchIDs = Set(model.refs.map { "ref:" + $0.name })
        // The branch checked out here, one following nothing and one whose upstream is gone are a pull's business.
        XCTAssertEqual(model.pullableBranches.map(\.shortName), ["feature"])
        // A branch checked out in another work tree is git's to refuse, so it is left out as well.
        model.checkedOut = ["refs/heads/feature"]
        XCTAssertTrue(model.pullableBranches.isEmpty)
        // With nothing picked, Pull is left with the branch checked out.
        model.selectedBranchIDs = []
        XCTAssertTrue(model.pullableBranches.isEmpty)
    }

    @MainActor
    func testMergeTakesOnePickedBranchThatIsNotTheOneCheckedOut() {
        let model = GitGraphModel()
        let main = ref("main", head: true, upstream: "origin/main")
        let feature = ref("feature", upstream: "origin/feature")
        let tag = ref("v1", kind: .tag)
        model.refs = [main, feature]
        model.selectedBranchIDs = ["ref:" + feature.name]
        // Nothing is checked out: there is nothing to merge into.
        XCTAssertNil(model.mergeTarget(current: nil))
        // Only the branch checked out is picked: nothing comes in.
        XCTAssertNil(model.mergeTarget(current: "main"))
        // A branch picked beside it is what Merge takes.
        model.selectedBranchIDs.insert("ref:" + main.name)
        XCTAssertEqual(model.mergeTarget(current: "main")?.shortName, "feature")
        // A tag comes in the way a branch does.
        model.refs = [main, tag]
        model.selectedBranchIDs = ["ref:" + tag.name]
        XCTAssertEqual(model.mergeTarget(current: "main")?.shortName, "v1")
    }
}

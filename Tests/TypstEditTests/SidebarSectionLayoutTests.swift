import XCTest
@testable import TypstEdit

final class SidebarSectionLayoutTests: XCTestCase {
    func testDefaultAllocationScalesProportionallyAcrossHeights() {
        let layout = SidebarSectionLayout.default

        let tall = layout.allocate(
            availableHeight: 1000,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: true
        )
        let poolTall: CGFloat = 1000 - SidebarSectionLayout.sourceControlHeaderHeight - SidebarSectionLayout.issuesHeaderHeight - 2
        XCTAssertEqual(tall.files + tall.sourceControlBody + tall.issuesBody, poolTall, accuracy: 0.5)
        XCTAssertEqual(tall.files / poolTall, SidebarSectionLayout.defaultFiles, accuracy: 0.01)
        XCTAssertEqual(tall.sourceControlBody / poolTall, SidebarSectionLayout.defaultSourceControl, accuracy: 0.01)
        XCTAssertEqual(tall.issuesBody / poolTall, SidebarSectionLayout.defaultIssues, accuracy: 0.01)

        // Shorter window still gives Files the largest share instead of letting
        // Source Control or Issues crowd it out.
        let short = layout.allocate(
            availableHeight: 500,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: true
        )
        let poolShort: CGFloat = 500 - SidebarSectionLayout.sourceControlHeaderHeight - SidebarSectionLayout.issuesHeaderHeight - 2
        XCTAssertEqual(short.files + short.sourceControlBody + short.issuesBody, poolShort, accuracy: 0.5)
        XCTAssertGreaterThan(short.files, short.sourceControlBody)
        XCTAssertGreaterThan(short.sourceControlBody, short.issuesBody)
    }

    func testCollapsingSectionFreesSpaceWithoutLosingWeights() {
        let layout = SidebarSectionLayout(filesWeight: 0.4, sourceControlWeight: 0.4, issuesWeight: 0.2)

        let issuesCollapsed = layout.allocate(
            availableHeight: 700,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: false
        )
        XCTAssertEqual(issuesCollapsed.issuesBody, 0)
        XCTAssertEqual(issuesCollapsed.files, issuesCollapsed.sourceControlBody, accuracy: 0.5)

        let bothCollapsed = layout.allocate(
            availableHeight: 700,
            showsSourceControl: true,
            isSourceControlExpanded: false,
            showsIssues: true,
            isIssuesExpanded: false
        )
        XCTAssertEqual(bothCollapsed.sourceControlBody, 0)
        XCTAssertEqual(bothCollapsed.issuesBody, 0)
        let expectedFiles = 700 - SidebarSectionLayout.sourceControlHeaderHeight - SidebarSectionLayout.issuesHeaderHeight - 2
        XCTAssertEqual(bothCollapsed.files, expectedFiles, accuracy: 0.5)
    }

    func testResizeFilesVsSourceControlPreservesIssuesWeight() {
        let start = SidebarSectionLayout.default
        let startHeights = start.allocate(
            availableHeight: 800,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: true
        )

        let resized = start.resizedFilesVsSourceControl(
            delta: 100,
            startHeights: startHeights,
            showsIssues: true,
            isIssuesExpanded: true
        )
        XCTAssertGreaterThan(resized.filesWeight, start.filesWeight)
        XCTAssertLessThan(resized.sourceControlWeight, start.sourceControlWeight)
        XCTAssertEqual(resized.issuesWeight, start.issuesWeight, accuracy: 0.001)
    }

    func testResizeUpperVsIssuesRespectsMinimums() {
        let start = SidebarSectionLayout.default
        let startHeights = start.allocate(
            availableHeight: 700,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: true
        )

        // Huge downward drag tries to crush Issues; clamped to minIssuesBodyHeight.
        let shrunk = start.resizedUpperVsIssues(
            delta: 5000,
            upperIsSourceControl: true,
            startHeights: startHeights
        )
        let shrunkHeights = shrunk.allocate(
            availableHeight: 700,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: true
        )
        XCTAssertEqual(shrunkHeights.issuesBody, SidebarSectionLayout.minIssuesBodyHeight, accuracy: 0.5)

        // Huge upward drag tries to crush Source Control; clamped to minSourceControlBodyHeight.
        let grown = start.resizedUpperVsIssues(
            delta: -5000,
            upperIsSourceControl: true,
            startHeights: startHeights
        )
        let grownHeights = grown.allocate(
            availableHeight: 700,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: true
        )
        XCTAssertEqual(grownHeights.sourceControlBody, SidebarSectionLayout.minSourceControlBodyHeight, accuracy: 0.5)
    }

    func testVeryShortWindowScalesDownGracefully() {
        let layout = SidebarSectionLayout.default
        let tiny = layout.allocate(
            availableHeight: 160,
            showsSourceControl: true,
            isSourceControlExpanded: true,
            showsIssues: true,
            isIssuesExpanded: true
        )
        XCTAssertGreaterThan(tiny.files, 0)
        XCTAssertGreaterThan(tiny.sourceControlBody, 0)
        XCTAssertGreaterThan(tiny.issuesBody, 0)
    }
}

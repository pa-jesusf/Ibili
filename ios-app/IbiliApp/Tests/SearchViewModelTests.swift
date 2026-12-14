import XCTest
@testable import Ibili

@MainActor
final class SearchViewModelTests: XCTestCase {
    func testCategorySubmitSynchronizesQueryAndFilter() {
        let vm = SearchViewModel(automaticallyLoads: false)
        let category = SearchCategories.all.first!

        XCTAssertTrue(vm.submit(query: category.name, category: category))

        XCTAssertEqual(vm.query, category.name)
        XCTAssertEqual(vm.submittedQuery, category.name)
        XCTAssertEqual(vm.selectedType, .video)
        XCTAssertEqual(vm.selectedCategory, category)
        XCTAssertTrue(vm.hasActiveSubmittedQuery)
        XCTAssertTrue(vm.results.isEmpty)
    }

    func testManualSubmitClearsCategoryButKeepsResultsMode() {
        let vm = SearchViewModel(automaticallyLoads: false)
        let category = SearchCategories.all.first!

        XCTAssertTrue(vm.submit(query: category.name, category: category))
        vm.query = "  手动关键词  "
        XCTAssertTrue(vm.submit())

        XCTAssertEqual(vm.query, "手动关键词")
        XCTAssertEqual(vm.submittedQuery, "手动关键词")
        XCTAssertNil(vm.selectedCategory)
        XCTAssertTrue(vm.hasActiveSubmittedQuery)
    }

    func testClearingQueryReturnsToLandingAndResetsFilters() {
        let vm = SearchViewModel(automaticallyLoads: false)
        let category = SearchCategories.all.first!

        XCTAssertTrue(vm.submit(query: category.name, category: category))
        vm.order = .click
        vm.durationFilter = .over60
        vm.handleQueryTextChanged("")

        XCTAssertEqual(vm.query, "")
        XCTAssertEqual(vm.submittedQuery, "")
        XCTAssertFalse(vm.hasActiveSubmittedQuery)
        XCTAssertNil(vm.selectedCategory)
        XCTAssertEqual(vm.selectedType, .video)
        XCTAssertEqual(vm.order, .totalrank)
        XCTAssertEqual(vm.durationFilter, .any)
    }

    func testEmptySubmitDoesNotEnterResultsMode() {
        let vm = SearchViewModel(automaticallyLoads: false)

        vm.query = "   "

        XCTAssertFalse(vm.submit())
        XCTAssertEqual(vm.query, "   ")
        XCTAssertEqual(vm.submittedQuery, "")
        XCTAssertFalse(vm.hasActiveSubmittedQuery)
    }

    func testFilterIndicatorIgnoresOtherResultTypes() {
        let video = SearchFilterSelection(category: SearchCategories.all.first)
        let user = SearchFilterSelection(userKind: .up)
        let article = SearchFilterSelection(articleOrder: .click)
        for type in SearchResultType.allCases {
            XCTAssertFalse(SearchFilterSelection().isActive(for: type))
            XCTAssertEqual(video.isActive(for: type), type == .video)
            XCTAssertEqual(user.isActive(for: type), type == .user)
            XCTAssertEqual(article.isActive(for: type), type == .article)
        }
    }

    func testResultColumnsFollowTypeAndDestinationWidth() {
        XCTAssertEqual(SearchResultType.user.columnCount(width: 1024, preferredColumns: 4, columnLimit: nil), 2)
        XCTAssertEqual(SearchResultType.user.columnCount(width: 518, preferredColumns: 4, columnLimit: 2), 1)
        for type in [SearchResultType.bangumi, .movie] {
            XCTAssertEqual(type.columnCount(width: 1024, preferredColumns: 4, columnLimit: nil), 1)
            XCTAssertEqual(type.columnCount(width: 518, preferredColumns: 4, columnLimit: 2), 1)
        }
        for type in [SearchResultType.video, .live, .article] {
            XCTAssertEqual(type.columnCount(width: 1024, preferredColumns: 4, columnLimit: nil), 4)
            XCTAssertEqual(type.columnCount(width: 518, preferredColumns: 3, columnLimit: 2), 2)
        }
    }
}

final class RootSearchStateTests: XCTestCase {
    func testPresentationActivatesEditingWithoutEnteringResults() {
        var state = RootSearchState()

        state.send(.presentationChanged(true))

        XCTAssertEqual(state.phase, .editing)
        XCTAssertTrue(state.isPresented)
    }

    func testSubmitKeepsSearchPresentedWhileShowingResults() {
        var state = RootSearchState()
        state.send(.presentationChanged(true))

        state.send(.submitted)

        XCTAssertEqual(state.phase, .results)
        XCTAssertTrue(state.isPresented)
    }

    func testClearingQueryReturnsToLandingWithoutDismissingSearch() {
        var state = RootSearchState()
        state.send(.presentationChanged(true))
        state.send(.submitted)

        state.send(.queryCleared)

        XCTAssertEqual(state.phase, .editing)
        XCTAssertTrue(state.isPresented)
    }

    func testTabletSubmissionReleasesTabsWhileNativeFieldClearsItself() {
        var state = RootSearchState(collapseOnSubmit: true)
        state.send(.presentationChanged(true))
        state.send(.submitted)
        state.send(.presentationChanged(false))

        XCTAssertFalse(state.isPresented)
        XCTAssertEqual(state.phase, .restoringQuery)
        state.send(.queryRestored)
        XCTAssertEqual(state.phase, .inactive)
    }

    func testNewEditTakesPriorityOverPendingQueryRestoration() {
        var state = RootSearchState(collapseOnSubmit: true)
        state.send(.presentationChanged(true))
        state.send(.submitted)
        state.send(.presentationChanged(true))
        state.send(.queryRestored)

        XCTAssertEqual(state.phase, .editing)
        XCTAssertTrue(state.isPresented)
    }

    func testHistorySelectionDoesNotPresentAnInactiveSearchField() {
        var state = RootSearchState(collapseOnSubmit: true)
        state.send(.submitted)
        XCTAssertEqual(state.phase, .inactive)
    }

    func testSystemDismissEndsPhoneSearchSession() {
        var state = RootSearchState()
        state.send(.presentationChanged(true))
        state.send(.submitted)
        state.send(.queryCleared)

        state.send(.presentationChanged(false))

        XCTAssertEqual(state.phase, .inactive)
        XCTAssertFalse(state.isPresented)
    }
}

import Testing
@testable import Aidoku

@Suite struct LibrarySizeFilterTests {
    @Test func chapterCountBoundaries() {
        let cases: [(Int, LibraryFilter.Size?)] = [
            (0, nil),
            (1, .mini), (24, .mini),
            (25, .compact), (49, .compact),
            (50, .regular), (99, .regular),
            (100, .long), (250, .long)
        ]

        for (count, expected) in cases {
            let matching = LibraryFilter.Size.allCases.filter { $0.contains(count) }
            let expectedMatches = expected.map { [$0] } ?? []
            #expect(matching == expectedMatches)
        }
    }
}

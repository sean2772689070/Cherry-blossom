import Foundation
import Testing
@testable import MiniCare

@Test func directorySpillPreservesExactTotalsAcrossBatches() throws {
    let totals = DirectoryTotals()
    for _ in 0..<3 {
        for index in 0..<1_025 { try totals.add("/fixture/\(index)", bytes: Int64(index)) }
    }
    let result = try totals.largest(limit: 10)
    #expect(totals.count == 1_025)
    #expect(result.map(\.size) == (1_015..<1_025).reversed().map { Int64($0 * 3) })
    #expect(try totals.largest(limit: 10).map(\.size) == result.map(\.size))
}

@Test func cancelledDirectorySpillDoesNotStartFinalDatabaseSort() async throws {
    try await Task.detached {
        let totals = DirectoryTotals()
        for index in 0..<1_025 { try totals.add("/fixture/\(index)", bytes: Int64(index)) }
        withUnsafeCurrentTask { $0?.cancel() }
        #expect(throws: CancellationError.self) { try totals.largest() }
    }.value
}

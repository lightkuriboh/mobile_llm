import CryptoKit
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testModelImportChecksContentsBeforeReportingSuccess() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("weights")
    let destination = root.appendingPathComponent("weights.import")
    let bytes = Data("fixture".utf8)
    try bytes.write(to: source)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

    _ = try ModelFiles.Transfer().copy(
      source, to: destination, size: Int64(bytes.count), digest: digest, progress: { _ in }
    )
    XCTAssertEqual(try Data(contentsOf: destination), bytes)

    XCTAssertThrowsError(try ModelFiles.Transfer().copy(
      source, to: destination, size: Int64(bytes.count), digest: "wrong", progress: { _ in }
    )) { error in
      XCTAssertEqual(error as? ModelFiles.Transfer.Failure, .invalidFile)
    }

    _ = try ModelFiles.Transfer().copy(
      source, to: destination, size: Int64(bytes.count) + 1, digest: "primary",
      alternate: (Int64(bytes.count), digest), progress: { _ in }
    )
    XCTAssertEqual(try Data(contentsOf: destination), bytes)

    let cancelled = ModelFiles.Transfer()
    cancelled.cancel()
    XCTAssertThrowsError(try cancelled.copy(
      source, to: destination, size: Int64(bytes.count), digest: digest, progress: { _ in }
    )) { error in
      XCTAssertEqual(error as? ModelFiles.Transfer.Failure, .cancelled)
    }
  }

  func testAdapterCopyReturnsDigestAndEnforcesMaximumSize() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("adapter")
    let destination = root.appendingPathComponent("adapter.import")
    let bytes = Data("adapter fixture".utf8)
    try bytes.write(to: source)
    let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

    let digest = try ModelFiles.Transfer().copy(
      source, to: destination, size: Int64(bytes.count) + 1, digest: nil, progress: { _ in }
    )
    XCTAssertEqual(digest, expected)
    XCTAssertEqual(try Data(contentsOf: destination), bytes)
    XCTAssertThrowsError(try ModelFiles.Transfer().copy(
      source, to: destination, size: Int64(bytes.count) - 1, digest: nil, progress: { _ in }
    )) { error in
      XCTAssertEqual(error as? ModelFiles.Transfer.Failure, .invalidFile)
    }
  }
}

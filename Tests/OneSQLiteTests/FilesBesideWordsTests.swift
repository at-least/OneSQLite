import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// The words for files that a test may not make: another user's, and one on a disk that is mounted for reading alone.
@Suite struct FilesBesideWordsTests {
  @Test func aFileOfAnotherUserIsToldWithWhoseItIsAndItsPermissions() {
    var found = stat()
    found.st_uid = 0
    found.st_mode = S_IFREG | 0o640
    let words = FileLayer.wayToWrite(found, refusedFor: EACCES)
    #expect(
      words.hasPrefix(
        "it belongs to the user `root` (0) and has the permissions 0640, and this process runs as the user "
      ), "it says: \(words)")
    #expect(words.hasSuffix("(\(geteuid())): give this process the right to write it"))
  }

  @Test func aUserThatTheSystemHasNoNameOfIsToldByItsNumber() {
    var found = stat()
    found.st_uid = 3_999_999_999
    found.st_mode = S_IFREG | 0o600
    let words = FileLayer.wayToWrite(found, refusedFor: EACCES)
    #expect(words.hasPrefix("it belongs to the user 3999999999 and has"), "it says: \(words)")
  }

  /// No permission mends it, whoever's the file is.
  @Test func aFileOnADiskThatIsMountedForReadingAloneIsToldForItsDisk() {
    #expect(
      FileLayer.wayToWrite(stat(), refusedFor: EROFS)
        == "its disk is mounted for reading alone: have it mounted so that files on it can be written"
    )
  }
}

import Foundation

// asked from a process of its own: the system names no lock to the process that holds it
let arguments = CommandLine.arguments
func end(saying words: String) -> Never {
  FileHandle.standardError.write(Data("OneSQLiteLockAsker \(words)\n".utf8))
  exit(2)
}
guard arguments.count == 2 else {
  end(
    saying:
      "got \(arguments.count - 1) arguments, wanted one, the path of a database file: run OneSQLiteLockAsker <path>"
  )
}
let file = unsafe open(arguments[1], O_RDWR | O_CLOEXEC)
guard file >= 0 else {
  end(saying: "cannot open \(arguments[1]): \(unsafe String(cString: strerror(errno)))")
}
// the bytes that each of SQLite's connections holds a shared lock on while it has a file in WAL open
var lock = flock()
lock.l_type = Int16(F_WRLCK)
lock.l_whence = Int16(SEEK_SET)
lock.l_start = 0x4000_0002
lock.l_len = 510
guard unsafe fcntl(file, F_GETLK, &lock) != -1 else {
  end(saying: "got no answer to F_GETLK: \(unsafe String(cString: strerror(errno)))")
}
print(lock.l_type == Int16(F_UNLCK) ? "no process" : "process \(lock.l_pid)")

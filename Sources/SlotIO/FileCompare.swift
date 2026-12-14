import Darwin
import SystemPackage

enum FileCompare {
  /// Compares the full contents of both descriptors from offset 0.
  static func sameBytes(_ a: borrowing FileDescriptor, _ b: borrowing FileDescriptor) throws(Errno) -> Bool {
    let size: Int = 64 * 1024
    let fdA: CInt = a.rawValue, fdB: CInt = b.rawValue
    return try withUnsafeTemporaryAllocation(byteCount: size, alignment: 16) { bufA throws(Errno) -> Bool in
      try withUnsafeTemporaryAllocation(byteCount: size, alignment: 16) { bufB throws(Errno) -> Bool in
        var offset: off_t = 0
        while true {
          let n: Int = try fill(fdA, bufA, at: offset)
          let m: Int = try fill(fdB, bufB, at: offset)
          guard n == m, bufA[..<n].elementsEqual(bufB[..<m]) else { return false }
          if n < size { return true }
          offset += off_t(n)
        }
      }
    }
  }

  /// Reads until `buffer` is full or EOF; returns the byte count.
  private static func fill(_ fd: CInt, _ buffer: UnsafeMutableRawBufferPointer, at offset: off_t) throws(Errno) -> Int {
    var total: Int = 0
    while total < buffer.count {
      let n: Int = pread(fd, buffer.baseAddress! + total, buffer.count - total, offset + off_t(total))
      if n < 0 { if errno == EINTR { continue }; throw Errno(rawValue: errno) }
      if n == 0 { break }
      total += n
    }
    return total
  }
}

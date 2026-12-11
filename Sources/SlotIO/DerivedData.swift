import Darwin
import Subprocess
import SystemPackage

/// Xcode's DerivedData project folders, matched to a workspace by the `WorkspacePath` in their `info.plist`.
public enum DerivedData {
  public static var defaultRoot: FilePath { homeDirectory().appending("Library/Developer/Xcode/DerivedData") }

  /// Folders whose workspace is `tree` itself (a package opened by its directory) or anywhere below it.
  static func folders(workspaceUnder tree: FilePath, root: FilePath = defaultRoot) async -> [FilePath] {
    owned(by: tree, in: await workspaces(root: root))
  }

  /// The workspace must be absolute with no `.` or `..` component, so a prefix match cannot escape `tree`.
  static func owned(by tree: FilePath, in workspaces: [(folder: FilePath, workspace: String)]) -> [FilePath] {
    let path: String = tree.string
    return workspaces.filter { (w: (folder: FilePath, workspace: String)) -> Bool in
      w.workspace.hasPrefix("/")
        && FilePath(w.workspace).components.allSatisfy { (c: FilePath.Component) -> Bool in c.kind == .regular }
        && (w.workspace == path || w.workspace.hasPrefix(path + "/"))
    }.map { (w: (folder: FilePath, workspace: String)) -> FilePath in w.folder }
  }

  /// Every project folder under `root` with the workspace Xcode recorded for it; unreadable ones are skipped.
  static func workspaces(root: FilePath) async -> [(folder: FilePath, workspace: String)] {
    let names: [String]
    do {
      names = try Dir.open(root).names()
    } catch {
      return []
    }
    var result: [(folder: FilePath, workspace: String)] = []
    for name in names.sorted() {
      let folder: FilePath = root.appending(name)
      guard hasPlist(folder), let workspace: String = await workspacePath(folder.appending("info.plist")) else {
        continue
      }
      result.append((folder, workspace))
    }
    return result
  }

  /// A real directory (not a symlink) holding a regular `info.plist`.
  private static func hasPlist(_ folder: FilePath) -> Bool {
    do {
      guard case .file? = try Dir.open(folder).entry("info.plist") else { return false }
      return true
    } catch {
      return false
    }
  }

  /// `plutil -convert json` cannot be used: Xcode's `LastAccessedDate` is a date, which JSON cannot hold.
  private static func workspacePath(_ plist: FilePath) async -> String? {
    let args: [String] = ["-extract", "WorkspacePath", "raw", "-expect", "string", "-o", "-", plist.string]
    guard
      let result: ExecutionResult<Void, BytesOutput, DiscardedOutput> = try? await Subprocess.run(
        .path("/usr/bin/plutil"), arguments: Arguments(args), output: .bytes(limit: 1 << 16), error: .discarded),
      result.terminationStatus.isSuccess
    else { return nil }
    var bytes: [UInt8] = result.standardOutput
    if bytes.last == UInt8(ascii: "\n") { bytes.removeLast() }
    return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
  }
}

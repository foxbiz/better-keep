import Foundation

/// Only a ready marker makes a complete batch visible to the app.
enum ImageShareInbox {
  static let groupID = "group.io.foxbiz.betterKeep.imageShare"

  static func store() throws -> ImageShareStore {
    #if os(iOS)
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: groupID
    ) else { throw ImageShareError.unavailable }
    return try ImageShareStore(root: container.appendingPathComponent("ImageShares", isDirectory: true))
    #else
    throw ImageShareError.unavailable
    #endif
  }

  static func pending() throws -> [[String: Any]] { try store().pending() }
  static func complete(_ id: String) throws { try store().complete(id) }
  static func failed(_ id: String) throws -> Int { try store().failed(id) }
  static func setOwner(_ owner: ImageShareOwner) throws { try store().setOwner(owner) }
  static func seal() throws { try store().seal() }
  static func unowned() throws -> [String] { try store().unowned() }
  static func adopt(_ ids: [String]) throws { try store().adopt(ids) }
}

/// The local library a batch was shared into and, once known, its account.
/// Sign-out replaces the library, so only the account can match a later one.
struct ImageShareOwner: Codable, Equatable {
  let library: String
  var account: String?

  func mayEnter(_ current: ImageShareOwner) -> Bool {
    account.map { $0 == current.account } ?? (library == current.library)
  }
}

enum ImageShareError: Error { case unavailable, tooLarge, timedOut }

struct ImageShareStore {
  static let maxImageBytes = 50 * 1024 * 1024
  static let maxAttempts = 3
  static let retention: TimeInterval = 7 * 24 * 60 * 60
  static let partialRetention: TimeInterval = 60 * 60
  let root: URL

  init(root: URL) throws {
    self.root = root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Self.protect(root)
  }

  static func protect(_ url: URL) throws {
    #if os(iOS)
    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
    #endif
    var resource = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try resource.setResourceValues(values)
  }

  static func write(_ data: Data, to url: URL) throws {
    var options: Data.WritingOptions = [.atomic]
    #if os(iOS)
    options.insert(.completeFileProtection)
    #endif
    try data.write(to: url, options: options)
    try protect(url)
  }

  func directory(_ id: String) throws -> URL {
    guard UUID(uuidString: id) != nil else { throw CocoaError(.fileReadInvalidFileName) }
    return root.appendingPathComponent(id, isDirectory: true)
  }

  // The extension often runs without the app, so the open library is kept in
  // this file. Every sign-out removes it first. Without it a batch has no owner.
  private var marker: URL { root.appendingPathComponent("owner.json") }

  private static func readOwner(_ url: URL) throws -> ImageShareOwner? {
    try readIfPresent(url).flatMap { try? JSONDecoder().decode(ImageShareOwner.self, from: $0) }
  }

  private static func writeOwner(_ owner: ImageShareOwner, to url: URL) throws {
    try write(JSONEncoder().encode(owner), to: url)
  }

  private static func ownerFile(_ directory: URL) -> URL {
    directory.appendingPathComponent("owner.json")
  }

  /// The owner is fixed here, before any image is copied. Copying may end after
  /// the library was replaced.
  func create(_ id: String) throws -> URL {
    let directory = try directory(id)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Self.protect(directory)
    if let owner = try? Self.readOwner(marker) {
      try Self.writeOwner(owner, to: Self.ownerFile(directory))
    }
    return directory
  }

  func setOwner(_ owner: ImageShareOwner) throws {
    if (try? Self.readOwner(marker)) != owner { try Self.writeOwner(owner, to: marker) }
    claimForAccount(owner)
  }

  /// Must succeed before the open library is replaced.
  func seal() throws {
    if let owner = try? Self.readOwner(marker) { claimForAccount(owner) }
    do { try FileManager.default.removeItem(at: marker) }
    catch let error as CocoaError where error.code == .fileNoSuchFile {}
  }

  // Notes of a library belong to the account that signs in to it. So do batches
  // shared into it. One that cannot be updated now is asked about later.
  private func claimForAccount(_ owner: ImageShareOwner) {
    guard owner.account != nil, let directories = try? directories() else { return }
    for directory in directories {
      let file = Self.ownerFile(directory)
      guard let old = try? Self.readOwner(file), old.account == nil, old.library == owner.library else { continue }
      try? Self.writeOwner(owner, to: file)
    }
  }

  private func directories() throws -> [URL] {
    let keys: [URLResourceKey] = [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
    return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys).filter {
      guard UUID(uuidString: $0.lastPathComponent) != nil else { return false }
      let values = try $0.resourceValues(forKeys: Set(keys))
      return values.isDirectory == true && values.isSymbolicLink != true
    }
  }

  private static func names(_ data: Data?) -> [String]? {
    guard let names = data.flatMap({ try? JSONDecoder().decode([String].self, from: $0) }),
      !names.isEmpty, names.count <= 50, names.allSatisfy(safeName) else { return nil }
    return names
  }

  /// Complete batches that no account can claim by itself. Only the user can say.
  func unowned() throws -> [String] {
    guard let current = try Self.readOwner(marker) else { return [] }
    return try directories().filter { directory in
      guard let data = try? Self.readIfPresent(directory.appendingPathComponent("ready.json")),
        Self.names(data) != nil, let count = try? attempts(directory), count < Self.maxAttempts
      else { return false }
      // An owner that cannot be read now may still exist.
      guard case let .success(owner) = Result(catching: { try Self.readOwner(Self.ownerFile(directory)) })
      else { return false }
      return owner.map { $0.account == nil && $0.library != current.library } ?? true
    }.map(\.lastPathComponent)
  }

  func adopt(_ ids: [String]) throws {
    guard let current = try Self.readOwner(marker) else { return }
    for id in try unowned() where ids.contains(id) {
      try Self.writeOwner(current, to: Self.ownerFile(directory(id)))
    }
  }

  /// Batches of the open library. Others stay untouched until their account returns.
  func pending(now: Date = Date()) throws -> [[String: Any]] {
    let current = (try? Self.readOwner(marker)) ?? nil
    let directories = try directories()
    var batches: [(Date, String, [String: Any])] = []
    for directory in directories {
      let created = try directory.resourceValues(forKeys: [.creationDateKey]).creationDate ?? now
      let age = now.timeIntervalSince(created)
      let owner = (try? Self.readOwner(Self.ownerFile(directory))) ?? nil
      let ours = current.flatMap { owner?.mayEnter($0) } ?? false
      let ready: Data?
      let count: Int
      do {
        ready = try Self.readIfPresent(directory.appendingPathComponent("ready.json"))
        count = try attempts(directory)
      } catch {
        // Keep this batch for retry without blocking other shares. A locked device
        // also ends here, so only a batch known to be ours may expire.
        if ours && age > Self.retention { try FileManager.default.removeItem(at: directory) }
        continue
      }
      guard let names = Self.names(ready) else {
        if age > Self.partialRetention { try FileManager.default.removeItem(at: directory) }
        continue
      }
      guard count < Self.maxAttempts else {
        if age > Self.retention { try FileManager.default.removeItem(at: directory) }
        continue
      }
      // A complete batch never expires: its account may return at any time.
      guard ours else { continue }
      let paths = names.map { directory.appendingPathComponent($0).path }
      batches.append((created, directory.lastPathComponent, ["id": directory.lastPathComponent, "paths": paths]))
    }
    return batches.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }.map { $0.2 }
  }

  private static func safeName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
  }

  private static func readIfPresent(_ url: URL) throws -> Data? {
    // Protection/other I/O errors must remain retryable, not become corruption
    // that hides a ready batch or expires it under the shorter partial lifetime.
    do { return try Data(contentsOf: url) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
  }

  private func attempts(_ directory: URL) throws -> Int {
    let file = directory.appendingPathComponent("attempts.json")
    guard let data = try Self.readIfPresent(file) else { return 0 }
    // A corrupt attempt record is quarantined too, never reset into an infinite retry.
    return (try? JSONDecoder().decode(Int.self, from: data)) ?? Self.maxAttempts
  }

  func failed(_ id: String) throws -> Int {
    let directory = try directory(id)
    let count = min(Self.maxAttempts, max(0, try attempts(directory)) + 1)
    try Self.write(JSONEncoder().encode(count), to: directory.appendingPathComponent("attempts.json"))
    return count
  }

  func complete(_ id: String) throws {
    let directory = try directory(id)
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
  }

  static func copyImage(from source: URL, to destination: URL) throws {
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    guard try input.seekToEnd() <= maxImageBytes else { throw ImageShareError.tooLarge }
    try input.seek(toOffset: 0)
    try write(Data(), to: destination)
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }
    var total = 0
    while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
      total += data.count
      guard total <= maxImageBytes else { throw ImageShareError.tooLarge }
      try output.write(contentsOf: data)
    }
  }
}

/// Serializes timeout/cancellation with the provider callback, including its file copy.
/// A late callback must neither resume twice nor recreate an abandoned batch.
final class ImageShareTransfer {
  private let lock = NSLock()
  private var completion: ((Result<String, Error>) -> Void)?
  private var progress: Progress?

  init(timeout: TimeInterval, completion: @escaping (Result<String, Error>) -> Void) {
    self.completion = completion
    DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout)) { [weak self] in
      self?.cancel(ImageShareError.timedOut)
    }
  }

  func attach(_ progress: Progress) {
    lock.lock()
    let finished = completion == nil
    if !finished { self.progress = progress }
    lock.unlock()
    if finished { progress.cancel() }
  }

  func resolve(_ copy: () throws -> String) {
    lock.lock()
    guard let completion else { lock.unlock(); return }
    let result = Result(catching: copy)
    self.completion = nil
    progress = nil
    lock.unlock()
    completion(result)
  }

  func cancel(_ error: Error = CancellationError()) {
    lock.lock()
    let completion = self.completion
    self.completion = nil
    let progress = self.progress
    self.progress = nil
    lock.unlock()
    progress?.cancel()
    completion?(.failure(error))
  }
}

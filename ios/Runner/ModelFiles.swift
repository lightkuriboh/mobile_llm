import CryptoKit
import Flutter
import UIKit
import UniformTypeIdentifiers

/// Implements the shared pocket/files protocol with iOS Files providers.
final class ModelFiles: NSObject, UIDocumentPickerDelegate {
  private let worker = DispatchQueue(label: "dev.localchat.model-import", qos: .userInitiated)
  private var channel: FlutterMethodChannel?
  private var pickerReply: FlutterResult?
  private var selectedURL: URL?
  private var transfer: Transfer?

  func register(on messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "pocket/files", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      self?.handle(call, reply: reply)
    }
  }

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    switch call.method {
    case "prepareStorage":
      do {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        var target = support
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        reply(nil)
      } catch {
        reply(FlutterError(code: "storageSetupFailed", message: nil, details: nil))
      }
    case "space":
      let attributes = try? FileManager.default.attributesOfFileSystem(forPath: support.path)
      reply(attributes?[.systemFreeSize] as? NSNumber)
    case "pick":
      let presenter = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .first { $0.activationState == .foregroundActive }?
        .windows.first { $0.isKeyWindow }?.rootViewController
      guard pickerReply == nil, let presenter, presenter.presentedViewController == nil else {
        reply(FlutterError(code: "importFailed", message: nil, details: nil))
        return
      }
      selectedURL = nil
      pickerReply = reply
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
      picker.delegate = self
      presenter.present(picker, animated: true)
    case "copy", "copyAdapter":
      let isAdapter = call.method == "copyAdapter"
      guard transfer == nil,
        let arguments = call.arguments as? [String: Any],
        let source = selectedURL, arguments["uri"] as? String == source.absoluteString,
        let path = arguments["destination"] as? String,
        isAdapter || arguments["sha"] is String,
        let bytes = arguments["bytes"] as? NSNumber
      else {
        reply(FlutterError(code: "importFailed", message: nil, details: nil))
        return
      }
      let sha = isAdapter ? nil : arguments["sha"] as? String
      selectedURL = nil
      let destination = URL(fileURLWithPath: path)
      let alternate: (size: Int64, digest: String)?
      if let size = arguments["alternateBytes"] as? NSNumber,
         let digest = arguments["alternateSha"] as? String {
        alternate = (size.int64Value, digest)
      } else {
        alternate = nil
      }
      let job = Transfer()
      transfer = job
      worker.async { [self] in
        let response: Any?
        do {
          let actual = try job.copy(
            source, to: destination, size: bytes.int64Value, digest: sha, alternate: alternate
          ) { count in
            DispatchQueue.main.async { self.channel?.invokeMethod("progress", arguments: count) }
          }
          response = isAdapter ? actual : nil
        } catch {
          try? FileManager.default.removeItem(at: destination)
          let code: String
          if case Transfer.Failure.invalidFile = error {
            code = isAdapter ? "invalidLoraAdapter" : "invalidWeightFile"
          } else {
            code = "importFailed"
          }
          response = FlutterError(code: code, message: nil, details: nil)
        }
        DispatchQueue.main.async {
          self.transfer = nil
          reply(response)
        }
      }
    case "cancel":
      selectedURL = nil
      transfer?.cancel()
      reply(nil)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    selectedURL = urls.first
    pickerReply?(selectedURL?.absoluteString)
    pickerReply = nil
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pickerReply?(nil)
    pickerReply = nil
  }

  final class Transfer {
    enum Failure: Error { case invalidFile, cancelled, readFailed }
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
      lock.lock()
      cancelled = true
      lock.unlock()
    }

    private func checkCancellation() throws {
      lock.lock()
      defer { lock.unlock() }
      if cancelled { throw Failure.cancelled }
    }

    func copy(
      _ source: URL, to destination: URL, size: Int64, digest: String?,
      alternate: (size: Int64, digest: String)? = nil,
      progress: (Int64) -> Void
    ) throws -> String {
      let scoped = source.startAccessingSecurityScopedResource()
      defer { if scoped { source.stopAccessingSecurityScopedResource() } }
      var coordinationError: NSError?
      let coordinator = NSFileCoordinator()
      var outcome: Result<String, Error> = .failure(Failure.readFailed)
      coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
        outcome = Result {
          try checkCancellation()
          let input = try FileHandle(forReadingFrom: url)
          defer { try? input.close() }
          guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw Failure.readFailed
          }
          let output = try FileHandle(forWritingTo: destination)
          defer { try? output.close() }
          var hash = SHA256()
          var count: Int64 = 0
          var lastReported: Int64 = 0
          let maximumSize = max(size, alternate?.size ?? size)
          while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try checkCancellation()
            count += Int64(chunk.count)
            guard count <= maximumSize else { throw Failure.invalidFile }
            try output.write(contentsOf: chunk)
            hash.update(data: chunk)
            if count - lastReported >= 16 * 1024 * 1024 {
              progress(count)
              lastReported = count
            }
          }
          try checkCancellation()
          let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
          if let digest {
            let primaryMatch = count == size && actual == digest
            let alternateMatch = count == alternate?.size && actual == alternate?.digest
            guard primaryMatch || alternateMatch else { throw Failure.invalidFile }
          }
          try output.synchronize()
          return actual
        }
      }
      if let coordinationError { throw coordinationError }
      return try outcome.get()
    }
  }
}

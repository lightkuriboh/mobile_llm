import CryptoKit
import Flutter
import OSLog
import UIKit
import UniformTypeIdentifiers

/// Implements the shared pocket/files protocol with iOS Files providers.
final class ModelFiles: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  private let logger = Logger(subsystem: "dev.localchat.mobile_llm_app", category: "ModelFiles")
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
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
      logger.error("Application Support directory unavailable")
      reply(FlutterError(code: "importFailed", message: "Application Support directory unavailable", details: nil))
      return
    }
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
        logger.error("Failed preparing iOS model storage: \(error.localizedDescription, privacy: .public)")
        reply(FlutterError(code: "storageSetupFailed", message: error.localizedDescription, details: nil))
      }
    case "space":
      worker.async { [weak self] in
        let available: NSNumber?
        do {
          try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
          let values = try support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
          if let capacity = values.volumeAvailableCapacityForImportantUsage {
            available = NSNumber(value: capacity)
          } else {
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: support.path)
            available = attrs[.systemFreeSize] as? NSNumber
          }
        } catch {
          self?.logger.warning("Failed reading available disk capacity: \(error.localizedDescription, privacy: .public)")
          let attrs = try? FileManager.default.attributesOfFileSystem(forPath: support.path)
          available = attrs?[.systemFreeSize] as? NSNumber
        }
        DispatchQueue.main.async {
          reply(available)
        }
      }
    case "pick":
      let presenter = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .first { $0.activationState == .foregroundActive }?
        .windows.first { $0.isKeyWindow }?.rootViewController
      guard pickerReply == nil, let presenter, presenter.presentedViewController == nil else {
        reply(FlutterError(code: "importFailed", message: "Document picker unavailable or already open", details: nil))
        return
      }
      selectedURL = nil
      pickerReply = reply
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
      picker.delegate = self
      picker.presentationController?.delegate = self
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
        reply(FlutterError(code: "importFailed", message: "Invalid import parameters or concurrent transfer", details: nil))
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
      worker.async { [weak self] in
        guard let self else { return }
        let response: Any?
        do {
          let actual = try job.copy(
            source, to: destination, size: bytes.int64Value, digest: sha, alternate: alternate
          ) { count in
            DispatchQueue.main.async { [weak self] in
              self?.channel?.invokeMethod("progress", arguments: count)
            }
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
          if case Transfer.Failure.cancelled = error {
            // Expected user cancellation.
          } else {
            self.logger.error("Model import failed [\(code, privacy: .public)]: \(error.localizedDescription, privacy: .public)")
          }
          response = FlutterError(code: code, message: error.localizedDescription, details: nil)
        }
        DispatchQueue.main.async { [weak self] in
          self?.transfer = nil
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

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    if let pending = pickerReply {
      pickerReply = nil
      pending(nil)
    }
  }

  final class Transfer {
    enum Failure: Error { case invalidFile, cancelled, readFailed }
    private let lock = NSLock()
    private var cancelled = false
    private var activeCoordinator: NSFileCoordinator?

    func cancel() {
      lock.lock()
      cancelled = true
      let coordinator = activeCoordinator
      lock.unlock()
      coordinator?.cancel()
    }

    private func setCoordinator(_ coordinator: NSFileCoordinator?) {
      lock.lock()
      activeCoordinator = coordinator
      let alreadyCancelled = cancelled
      lock.unlock()
      if alreadyCancelled {
        coordinator?.cancel()
      }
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
      setCoordinator(coordinator)
      defer { setCoordinator(nil) }
      var outcome: Result<String, Error> = .failure(Failure.readFailed)
      coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
        outcome = Result {
          try checkCancellation()
          let input = try FileHandle(forReadingFrom: url)
          defer { try? input.close() }
          try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
          )
          let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
          ]
          guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: attributes) else {
            throw Failure.readFailed
          }
          let output = try FileHandle(forWritingTo: destination)
          defer { try? output.close() }
          var hash = SHA256()
          var count: Int64 = 0
          var lastReported: Int64 = 0
          let maximumSize = max(size, alternate?.size ?? size)
          var done = false
          while !done {
            try autoreleasepool {
              try checkCancellation()
              guard let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty else {
                done = true
                return
              }
              count += Int64(chunk.count)
              guard count <= maximumSize else { throw Failure.invalidFile }
              try output.write(contentsOf: chunk)
              hash.update(data: chunk)
              if count - lastReported >= 16 * 1024 * 1024 {
                progress(count)
                lastReported = count
              }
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

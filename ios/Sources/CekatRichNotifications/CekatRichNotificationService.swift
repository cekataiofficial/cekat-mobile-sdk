#if os(iOS)
import Foundation
import UserNotifications

private final class CekatImageSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let maximumImageBytes: Int64 = 10 * 1024 * 1024
    weak var owner: CekatRichNotificationService?

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        owner?.didDownload(downloadTask, location: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.didComplete(task)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > Self.maximumImageBytes || totalBytesExpectedToWrite > Self.maximumImageBytes {
            downloadTask.cancel()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, CekatRichNotificationPayload.safeImageURL(url.absoluteString) != nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Set this as the superclass of the host's Notification Service Extension principal class.
/// The original alert and all userInfo are retained if downloading an image fails or times out.
open class CekatRichNotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    private var completion: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?
    private var currentTask: URLSessionDownloadTask?
    private lazy var sessionDelegate: CekatImageSessionDelegate = {
        let delegate = CekatImageSessionDelegate()
        delegate.owner = self
        return delegate
    }()
    private var session: URLSession?

    open override func didReceive(_ request: UNNotificationRequest,
                                  withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        guard let mutable = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        guard mutable.userInfo["cekat"] as? String == "1" else {
            contentHandler(mutable)
            return
        }
        guard let imageURL = CekatRichNotificationPayload(userInfo: mutable.userInfo).imageURL else {
            contentHandler(mutable)
            return
        }
        lock.lock()
        completion = contentHandler
        content = mutable
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration, delegate: sessionDelegate, delegateQueue: nil)
        self.session = session
        let task = session.downloadTask(with: imageURL)
        currentTask = task
        lock.unlock()
        task.resume()
    }

    open override func serviceExtensionTimeWillExpire() {
        finish()
    }

    fileprivate func didDownload(_ task: URLSessionDownloadTask, location: URL) {
        guard let response = task.response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode), let responseURL = response.url,
              CekatRichNotificationPayload.safeImageURL(responseURL.absoluteString) != nil else { return }
        lock.lock()
        guard task === currentTask, completion != nil else { lock.unlock(); return }
        lock.unlock()
        guard let attachment = Self.makeAttachment(location: location, response: response) else { return }
        lock.lock()
        if task === currentTask, completion != nil { content?.attachments.append(attachment) }
        lock.unlock()
    }

    fileprivate func didComplete(_ task: URLSessionTask) {
        lock.lock()
        guard task === currentTask, completion != nil else { lock.unlock(); return }
        lock.unlock()
        finish()
    }

    private static func makeAttachment(location: URL, response: HTTPURLResponse) -> UNNotificationAttachment? {
        let size = (try? location.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, Int64(size) <= CekatImageSessionDelegate.maximumImageBytes else { return nil }
        let extensions: [String: String] = ["image/jpeg": "jpg", "image/png": "png", "image/gif": "gif",
                                            "image/heic": "heic", "image/heif": "heif", "image/tiff": "tiff"]
        let pathExtension = response.url?.pathExtension.lowercased() ?? ""
        let allowed = Set(extensions.values).union(["jpeg", "tif"])
        guard let ext = extensions[response.mimeType?.lowercased() ?? ""] ?? (allowed.contains(pathExtension) ? pathExtension : nil) else { return nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("image.\(ext)")
            try FileManager.default.moveItem(at: location, to: file)
            return try UNNotificationAttachment(identifier: "cekat-image-0", url: file)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }

    private func finish() {
        lock.lock()
        let callback = completion
        let result = content?.copy() as? UNNotificationContent
        let task = currentTask
        let activeSession = session
        session = nil
        completion = nil
        content = nil
        currentTask = nil
        lock.unlock()
        task?.cancel()
        activeSession?.invalidateAndCancel()
        if let callback, let result { callback(result) }
    }
}
#endif

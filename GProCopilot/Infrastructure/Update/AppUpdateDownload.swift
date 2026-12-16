import Foundation

/// 每次下载独立 delegate；URLSession 原生支持 Task 取消，不使用浏览器下载或扩展属性 API。
final class AppUpdateDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void

    private init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    static func download(_ source: URL, _ destination: URL,
                         _ progress: @escaping @Sendable (Double) -> Void) async throws {
        let delegate = AppUpdateDownload(progress: progress)
        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 300
        let (temporaryFile, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: temporaryFile) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw AppUpdateError.invalidResponse }
        guard http.statusCode == 200 else { throw AppUpdateError.httpStatus(http.statusCode) }
        try FileManager.default.moveItem(at: temporaryFile, to: destination)
        progress(1)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress(min(1, max(0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}

import os

/// Loggers for Console.app: filter by the subsystem `nearglass`.
enum Log {
    static let video = Logger(subsystem: "nearglass", category: "video")
    static let session = Logger(subsystem: "nearglass", category: "session")
}

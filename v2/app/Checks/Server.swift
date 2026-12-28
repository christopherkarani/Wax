import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A Wax server that only this computer can reach.
struct Server {
    let address: URL
    private let process: Process

    init(in folder: URL) async throws {
        guard let program = Command.url(of: "Helpers/wax-server", or: "target/release/wax-server") else {
            throw Command.Problem("The Wax server is not where it should be.")
        }
        process = Process()
        process.executableURL = program
        let database = folder.appending(path: "server.db").path(percentEncoded: false)
        process.arguments = ["--listen", "127.0.0.1:0", "--database", database]
        let from = Pipe()
        process.standardOutput = from
        try process.run()
        // It says where it listens, and the system chose that.
        let said = await Task.detached {
            var said = Data()
            while !said.contains(UInt8(ascii: "\n")) {
                let more = from.fileHandleForReading.availableData
                if more.isEmpty { break }
                said += more
            }
            return String(decoding: said, as: UTF8.self)
        }.value
        guard let address = said.split(whereSeparator: \.isWhitespace).last.flatMap({ URL(string: String($0)) }), address.port != nil else {
            kill(process.processIdentifier, SIGKILL)
            throw Command.Problem("The Wax server does not start.")
        }
        self.address = address
    }

    func stop() {
        guard process.isRunning else { return }
        // On Linux, it does not hear of anything milder if it was started beside the main thread.
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
    }
}

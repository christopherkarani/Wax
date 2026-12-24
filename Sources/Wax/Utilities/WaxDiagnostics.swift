import Foundation
#if canImport(os)
import os
#endif

package enum WaxDiagnostics {
    package static func logSwallowed(
        _ error: any Error,
        context: StaticString,
        fallback: StaticString,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        #if canImport(os)
        let logger = Logger(subsystem: "com.wax.framework", category: "diagnostics")
        logger.error(
            "\(context, privacy: .public): \(String(describing: error), privacy: .private); fallback: \(fallback, privacy: .public) [\(fileID, privacy: .public):\(line)]"
        )
        #else
        let msg = "\(context): \(String(describing: error)); fallback: \(fallback) [\(fileID):\(line)]\n"
        if let data = msg.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
        #endif
    }
}

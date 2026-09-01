import Foundation
import SSTPCore

/// Extracts only the public app-supplied start marker from NetworkExtension
/// options.  NetworkExtension may bridge an NSData value back as either Data
/// or NSData, while the OS may add unrelated options that this protocol must
/// not interpret or persist.
enum StartMarkerOptionsError: Error, Equatable {
    case missing
    case malformed
}

enum StartMarkerOptions {
    static func marker(from options: [String: NSObject]?) throws -> Data {
        guard let options,
              let raw = options[EphemeralCredentialSender.startMarkerKey] else {
            throw StartMarkerOptionsError.missing
        }

        if let data = raw as? Data {
            return data
        }
        if let data = raw as? NSData {
            return Data(data)
        }
        throw StartMarkerOptionsError.malformed
    }
}

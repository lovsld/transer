import Foundation

/// Single home for the NOTCH_DEBUG_LOG env check; every debug line goes here.
func debugLog(_ msg: String) {
    guard ProcessInfo.processInfo.environment["NOTCH_DEBUG_LOG"] != nil else { return }
    FileHandle.standardError.write("notch: \(msg)\n".data(using: .utf8)!)
}
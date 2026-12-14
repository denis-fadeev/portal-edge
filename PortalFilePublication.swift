import Darwin
import Foundation

enum PortalFilePublication {
    static func publish(_ source: URL, named filename: String, in directory: URL,
                        beforeMove: ((URL) throws -> Void)? = nil) throws -> URL {
        let stem = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var number = 1
        while true {
            let name = number == 1 ? filename : stem + " (\(number))" + (ext.isEmpty ? "" : "." + ext)
            let destination = directory.appendingPathComponent(name, isDirectory: false)
            number += 1
            if let beforeMove {
                if FileManager.default.fileExists(atPath: destination.path) { continue }
                try beforeMove(destination)
                try Task.checkCancellation()
            }
            do {
                try move(source, to: destination)
                return destination
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                continue
            }
        }
    }

    static func move(_ source: URL, to destination: URL) throws {
        let failure = source.withUnsafeFileSystemRepresentation { original in
            destination.withUnsafeFileSystemRepresentation { target in
                guard let original, let target else { return EINVAL }
                return renamex_np(original, target, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
        if failure == EEXIST {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination])
        }
        if failure != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }
}

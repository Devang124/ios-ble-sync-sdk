//
//  DeviceBinding.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Records in `fileName` which device a storage directory belongs to. The binding is permanent;
/// only deleting the directory removes it. Use only while holding the directory's store lock.
enum DeviceBinding {
    static let fileName = "device"
    static let temporaryFileName = "device.binding"

    /// Returns if `deviceID` owns `directory`, binding it durably first if no device does.
    /// Throws `SyncError.deviceMismatch` or `SyncError.persistenceFailed`.
    static func bind(_ deviceID: UUID, in directory: URL) throws {
        let url = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return try write(deviceID, in: directory)
        }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8),
              let owner = UUID(uuidString: text) else { throw SyncError.persistenceFailed }
        guard owner == deviceID else { throw SyncError.deviceMismatch }
    }

    private static func write(_ deviceID: UUID, in directory: URL) throws {
        let temporaryPath = directory.appendingPathComponent(temporaryFileName).path
        let bytes = Array(deviceID.uuidString.utf8)
        let fd = open(temporaryPath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SyncError.persistenceFailed }
        let synchronized = writeAll(fd, bytes) && (fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0)
        close(fd)
        guard synchronized, rename(temporaryPath, directory.appendingPathComponent(fileName).path) == 0 else {
            unlink(temporaryPath)
            throw SyncError.persistenceFailed
        }
        let directoryDescriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { throw SyncError.persistenceFailed }
        defer { close(directoryDescriptor) }
        guard fsync(directoryDescriptor) == 0 else { throw SyncError.persistenceFailed }
    }

    /// Writes every byte, continuing after partial writes and retrying writes interrupted by a signal.
    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let result = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if result > 0 {
                offset += result
            } else if result < 0, errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

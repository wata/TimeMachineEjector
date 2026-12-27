//
//  Disk.swift
//  TimeMachineEjector
//

import Foundation
import os

enum Disk {
    struct Info: Equatable {
        struct PhysicalStore: Decodable, Equatable {
            let deviceIdentifier: String

            enum CodingKeys: String, CodingKey {
                case deviceIdentifier = "APFSPhysicalStore"
            }
        }

        let parentWholeDisk: String
        let volumeUUID: String?
        let deviceIdentifier: String?
        let volumeName: String?
        /// アンマウント中のボリュームでは空文字になる。
        let mountPoint: String?
        let physicalStores: [PhysicalStore]?
        let fileVault: Bool?
        let encryption: Bool?
        let locked: Bool?

        enum CodingKeys: String, CodingKey {
            case parentWholeDisk = "ParentWholeDisk"
            case volumeUUID = "VolumeUUID"
            case deviceIdentifier = "DeviceIdentifier"
            case volumeName = "VolumeName"
            case mountPoint = "MountPoint"
            case physicalStores = "APFSPhysicalStores"
            case fileVault = "FileVault"
            case encryption = "Encryption"
            case locked = "Locked"
        }

        var isMounted: Bool {
            guard let mountPoint else {
                return false
            }
            return !mountPoint.isEmpty
        }

        /// An encrypted APFS volume that is currently locked.
        var isEncryptedLocked: Bool {
            (fileVault == true || encryption == true) && locked == true
        }
    }

    static func parseInfo(_ data: Data) -> Info? {
        try? PropertyListDecoder().decode(Info.self, from: data)
    }

    /// `target` はマウントポイント・ボリューム UUID・デバイス識別子のいずれでもよい。
    /// UUID ならアンマウント中でも、ディスクが接続されていれば情報が返る。
    static func info(for target: String) async -> Info? {
        guard let result = await Command.diskutil("info", "-plist", target), result.isSuccess else {
            return nil
        }
        return parseInfo(result.output)
    }

    /// APFS のボリュームの ParentWholeDisk は合成されたコンテナなので、物理ストアをたどって実ディスクを求める。
    /// 実ディスクごとアンマウントすれば、Finder の取り出しと同じく同じディスク上の他のボリュームも外れる。
    static func physicalWholeDisk(of info: Info) async -> String {
        guard
            let store = info.physicalStores?.first,
            let storeInfo = await self.info(for: store.deviceIdentifier)
        else {
            return info.parentWholeDisk
        }
        return storeInfo.parentWholeDisk
    }

    /// 物理的な取り出しはしない。ディスクを挿したままにしておけば Back Up Now やスケジュールのバックアップでマウントし直せるため。
    static func unmountDisk(_ wholeDisk: String) async -> Bool {
        guard let result = await Command.diskutil("unmountDisk", wholeDisk) else {
            return false
        }
        if !result.isSuccess {
            AppLogger.error("diskutil unmountDisk \(wholeDisk) failed (\(result.exitStatus)): \(result.errorOutput)")
        }
        return result.isSuccess
    }

    static func mount(_ volumeUUID: String) async -> Bool {
        let mountResult = await Command.diskutil("mount", volumeUUID)
        if let mountResult {
            if mountResult.isSuccess {
                return true
            }
            AppLogger.error("diskutil mount \(volumeUUID) failed (\(mountResult.exitStatus)): \(mountResult.errorOutput)")
        }

        // 暗号化 APFS ボリュームが Locked のときだけ解錠を試みる。それ以外の失敗は従来どおり。
        guard let info = await info(for: volumeUUID), info.isEncryptedLocked else {
            return false
        }
        return await unlockAndMount(volumeUUID, info: info)
    }

    /// Reads the passphrase stored in the login keychain and unlocks/mounts the APFS volume via stdin.
    private static func unlockAndMount(_ volumeUUID: String, info: Info) async -> Bool {
        guard let passphrase = await EncryptedVolumeKeychain.passphrase(for: volumeUUID, volumeName: info.volumeName) else {
            AppLogger.error("No keychain passphrase for encrypted volume \(volumeUUID); unlock skipped")
            return false
        }
        guard let result = await Command.diskutil(["apfs", "unlockVolume", volumeUUID, "-stdinpassphrase"], stdin: passphrase) else {
            AppLogger.error("Couldn't run diskutil apfs unlockVolume for \(volumeUUID)")
            return false
        }
        if !result.isSuccess {
            AppLogger.error("diskutil apfs unlockVolume \(volumeUUID) failed (\(result.exitStatus)): \(result.errorOutput)")
            return false
        }
        // 解錠コマンドが成功しても、実際にマウントされるまで成功とみなさない。
        guard let mountedInfo = await Self.info(for: volumeUUID), mountedInfo.isMounted else {
            AppLogger.error("Encrypted volume \(volumeUUID) was unlocked but has no mount point")
            return false
        }
        AppLogger.notice("Unlocked and mounted encrypted volume \(volumeUUID) at \(mountedInfo.mountPoint ?? "")")
        return true
    }
}

/// Reads the passphrase of an encrypted APFS volume from the login keychain.
/// パスフレーズ本体はログに出さず、復号後のバイト列だけを呼び出し元へ返す。
enum EncryptedVolumeKeychain {
    static func passphrase(for volumeUUID: String, volumeName: String?) async -> Data? {
        var queries: [[String]] = [
            ["find-generic-password", "-s", volumeUUID, "-a", volumeUUID, "-w"]
        ]
        if let volumeName, !volumeName.isEmpty {
            queries.append(["find-generic-password", "-l", volumeName, "-D", "Encrypted Volume Password", "-w"])
        }
        for arguments in queries {
            guard let result = await Command.security(arguments) else { continue }
            // ステータスコードと有無だけを扱い、出力内容はログに残さない。
            guard result.isSuccess else {
                AppLogger.notice("Keychain lookup for encrypted volume \(volumeUUID) returned \(result.exitStatus)")
                continue
            }
            let stored = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stored.isEmpty else {
                AppLogger.error("Empty keychain entry for encrypted volume \(volumeUUID)")
                continue
            }
            if let decoded = decodePassphrase(stored) {
                return decoded
            }
        }
        return nil
    }

    /// Converts the hex string stored in the keychain back to raw bytes.
    /// 16 進として不正な文字列は、将来の保存形式変更に備えて原文の UTF-8 バイトとして扱う。
    static func decodePassphrase(_ stored: String) -> Data? {
        guard stored.count % 2 == 0, stored.utf8.allSatisfy({ isHexDigit($0) }) else {
            return stored.data(using: .utf8)
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(stored.count / 2)
        var index = stored.startIndex
        while index < stored.endIndex {
            let next = stored.index(index, offsetBy: 2)
            guard let byte = UInt8(stored[index..<next], radix: 16) else {
                return stored.data(using: .utf8)
            }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }
}

extension Disk.Info: Decodable {
    /// 既存の 4 引数初期化を維持しつつ、暗号化関連のプロパティを省略できる初期化子。
    init(
        parentWholeDisk: String,
        volumeUUID: String?,
        mountPoint: String?,
        physicalStores: [PhysicalStore]?,
        deviceIdentifier: String? = nil,
        volumeName: String? = nil,
        fileVault: Bool? = nil,
        encryption: Bool? = nil,
        locked: Bool? = nil
    ) {
        self.parentWholeDisk = parentWholeDisk
        self.volumeUUID = volumeUUID
        self.mountPoint = mountPoint
        self.physicalStores = physicalStores
        self.deviceIdentifier = deviceIdentifier
        self.volumeName = volumeName
        self.fileVault = fileVault
        self.encryption = encryption
        self.locked = locked
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        parentWholeDisk = try container.decode(String.self, forKey: .parentWholeDisk)
        volumeUUID = try container.decodeIfPresent(String.self, forKey: .volumeUUID)
        deviceIdentifier = try container.decodeIfPresent(String.self, forKey: .deviceIdentifier)
        volumeName = try container.decodeIfPresent(String.self, forKey: .volumeName)
        mountPoint = try container.decodeIfPresent(String.self, forKey: .mountPoint)
        physicalStores = try container.decodeIfPresent([PhysicalStore].self, forKey: .physicalStores)
        fileVault = try container.decodeIfPresent(Bool.self, forKey: .fileVault)
        encryption = try container.decodeIfPresent(Bool.self, forKey: .encryption)
        locked = try container.decodeIfPresent(Bool.self, forKey: .locked)
    }
}

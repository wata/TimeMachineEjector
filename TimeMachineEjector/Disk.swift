//
//  Disk.swift
//  TimeMachineEjector
//

import Foundation
import os
import Security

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
    static func info(for target: String, runner: CommandRunner = .default) async -> Info? {
        guard let result = await runner.diskutil("info", "-plist", target), result.isSuccess else {
            return nil
        }
        return parseInfo(result.output)
    }

    /// APFS のボリュームの ParentWholeDisk は合成されたコンテナなので、物理ストアをたどって実ディスクを求める。
    /// 実ディスクごとアンマウントすれば、Finder の取り出しと同じく同じディスク上の他のボリュームも外れる。
    static func physicalWholeDisk(of info: Info, runner: CommandRunner = .default) async -> String {
        guard
            let store = info.physicalStores?.first,
            let storeInfo = await self.info(for: store.deviceIdentifier, runner: runner)
        else {
            return info.parentWholeDisk
        }
        return storeInfo.parentWholeDisk
    }

    /// 物理的な取り出しはしない。ディスクを挿したままにしておけば Back Up Now やスケジュールのバックアップでマウントし直せるため。
    static func unmountDisk(_ wholeDisk: String, runner: CommandRunner = .default) async -> Bool {
        guard let result = await runner.diskutil("unmountDisk", wholeDisk) else {
            return false
        }
        if !result.isSuccess {
            AppLogger.error("diskutil unmountDisk \(wholeDisk) failed (\(result.exitStatus)): \(result.errorOutput)")
        }
        return result.isSuccess
    }

    static func mount(
        _ volumeUUID: String,
        runner: CommandRunner = .default,
        keychain: any KeychainReading = SystemKeychainReader()
    ) async -> Bool {
        let mountResult = await runner.diskutil("mount", volumeUUID)
        if let mountResult {
            if mountResult.isSuccess {
                return true
            }
            AppLogger.error("diskutil mount \(volumeUUID) failed (\(mountResult.exitStatus)): \(mountResult.errorOutput)")
        }

        // 暗号化 APFS ボリュームが Locked のときだけ解錠を試みる。それ以外の失敗は従来どおり。
        guard let info = await info(for: volumeUUID, runner: runner), info.isEncryptedLocked else {
            return false
        }
        return await unlockAndMount(volumeUUID, runner: runner, keychain: keychain)
    }

    /// Reads the passphrase stored in the login keychain and unlocks/mounts the APFS volume via stdin.
    private static func unlockAndMount(
        _ volumeUUID: String,
        runner: CommandRunner,
        keychain: any KeychainReading
    ) async -> Bool {
        guard let passphrase = await EncryptedVolumeKeychain.passphrase(for: volumeUUID, reader: keychain) else {
            AppLogger.error("No keychain passphrase for encrypted volume \(volumeUUID); unlock skipped")
            return false
        }
        guard let result = await runner.diskutil(["apfs", "unlockVolume", volumeUUID, "-stdinpassphrase"], stdin: passphrase) else {
            AppLogger.error("Couldn't run diskutil apfs unlockVolume for \(volumeUUID)")
            return false
        }
        if !result.isSuccess {
            AppLogger.error("diskutil apfs unlockVolume \(volumeUUID) failed (\(result.exitStatus)): \(result.errorOutput)")
            return false
        }
        // 解錠コマンドが成功しても、実際にマウントされるまで成功とみなさない。
        guard let mountedInfo = await info(for: volumeUUID, runner: runner), mountedInfo.isMounted else {
            AppLogger.error("Encrypted volume \(volumeUUID) was unlocked but has no mount point")
            return false
        }
        AppLogger.notice("Unlocked and mounted encrypted volume \(volumeUUID) at \(mountedInfo.mountPoint ?? "")")
        return true
    }
}

/// Reads the passphrase of an encrypted APFS volume from the login keychain.
/// パスフレーズ本体はログに出さず、復号後のバイト列だけを呼び出し元へ返す。
protocol KeychainReading: Sendable {
    /// Returns the raw passphrase bytes stored for `volumeUUID`, or nil when unavailable.
    func passphrase(for volumeUUID: String) async -> Data?
}

/// Reads the generic password item directly through Security.framework so that
/// the raw `Data` is returned unchanged (no hex interpretation) and keychain authorization
/// belongs to this app rather than `/usr/bin/security`.
struct SystemKeychainReader: KeychainReading {
    static func query(forVolumeUUID volumeUUID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: volumeUUID,
            kSecAttrAccount as String: volumeUUID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
    }

    func passphrase(for volumeUUID: String) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let query = Self.query(forVolumeUUID: volumeUUID)
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                switch status {
                case errSecSuccess:
                    // The keychain value may be binary (including NUL bytes); pass it through verbatim.
                    continuation.resume(returning: item as? Data)
                case errSecItemNotFound:
                    continuation.resume(returning: nil)
                default:
                    // Only the status code is logged; the passphrase is never logged.
                    AppLogger.notice("Keychain lookup for encrypted volume \(volumeUUID) returned \(status)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

enum EncryptedVolumeKeychain {
    /// Returns the raw passphrase bytes for `volumeUUID` using the injected (or system) keychain reader.
    static func passphrase(
        for volumeUUID: String,
        reader: any KeychainReading = SystemKeychainReader()
    ) async -> Data? {
        await reader.passphrase(for: volumeUUID)
    }
}

extension Disk.Info: Decodable {
    /// 既存の 4 引数初期化を維持しつつ、暗号化関連のプロパティを省略できる初期化子。
    init(
        parentWholeDisk: String,
        volumeUUID: String?,
        mountPoint: String?,
        physicalStores: [PhysicalStore]?,
        volumeName: String? = nil,
        fileVault: Bool? = nil,
        encryption: Bool? = nil,
        locked: Bool? = nil
    ) {
        self.parentWholeDisk = parentWholeDisk
        self.volumeUUID = volumeUUID
        self.mountPoint = mountPoint
        self.physicalStores = physicalStores
        self.volumeName = volumeName
        self.fileVault = fileVault
        self.encryption = encryption
        self.locked = locked
    }
}

//
//  EncryptedVolumeMountTests.swift
//  TimeMachineEjectorTests
//
//  Verifies unlocking and mounting of encrypted APFS volumes with mocked `diskutil` / `security`.
//  Never touches real disks or the real keychain.
//

import Foundation
import os
import XCTest
@testable import TimeMachineEjector

final class EncryptedVolumeMountTests: XCTestCase {
    private static let uuid = "321747EB-A237-41A1-9454-741905ECC5D6"
    private static let volumeName = "DATA"
    private static let lockedError = "This is an encrypted and locked APFS Volume; use \"diskutil apfs unlockVolume\""

    // MARK: - Unencrypted volume

    func testUnencryptedVolumeUsesPlainMountOnly() async {
        let uuid = Self.uuid
        let mock = CommandMock()
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["mount", uuid] }) { _ in
            Self.result(0, output: "Mounted disk5s2")
        })

        let succeeded = await Command.withExecutor(mock) {
            await Disk.mount(uuid)
        }

        XCTAssertTrue(succeeded)
        XCTAssertEqual(mock.invocations, [Invocation(executable: "/usr/sbin/diskutil", arguments: ["mount", uuid], stdin: nil)])
    }

    // MARK: - Encrypted + locked with a hex keychain value (12 bytes including NUL)

    func testEncryptedLockedHexPassphraseUnlocksViaStdin() async {
        let uuid = Self.uuid
        // Synthetic test value (not a real passphrase): 12 bytes including NUL bytes, expressed as 24 hex characters.
        let passphraseBytes: [UInt8] = [0x01, 0x00, 0x02, 0x00, 0x33, 0x00, 0x44, 0x00, 0x55, 0x00, 0x66, 0x00]
        let hex = passphraseBytes.map { String(format: "%02X", $0) }.joined()
        let expectedStdin = Data(passphraseBytes)
        let mock = CommandMock()
        let recorder = LogRecorder()

        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        }, oneShot: true)
        mock.add(.init(match: { $0 == "/usr/bin/security" && $1 == ["find-generic-password", "-s", uuid, "-a", uuid, "-w"] }) { _ in
            Self.result(0, output: hex + "\n")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { stdin in
            XCTAssertEqual(stdin, expectedStdin)
            return Self.result(0, output: "Unlocked and mounted APFS Volume")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: false, mountPoint: "/Volumes/DATA", uuid: uuid))
        }, oneShot: true)

        let succeeded = await Command.withExecutor(mock) {
            await AppLogger.withSink({ recorder.record($0) }) {
                await Disk.mount(uuid)
            }
        }

        XCTAssertTrue(succeeded)
        XCTAssertEqual(mock.invocations.map(\.arguments), [
            ["mount", uuid],
            ["info", "-plist", uuid],
            ["find-generic-password", "-s", uuid, "-a", uuid, "-w"],
            ["apfs", "unlockVolume", uuid, "-stdinpassphrase"],
            ["info", "-plist", uuid],
        ])
        // Raw bytes including NUL are passed to stdin as-is and are not truncated.
        XCTAssertEqual(mock.invocations[3].stdin, expectedStdin)
        XCTAssertEqual(mock.invocations[3].stdin?.count, 12)
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertFalse(logs.contains(hex), "The hex string must never appear in logs")
        XCTAssertTrue(logs.contains("Unlocked and mounted encrypted volume"))
    }

    // MARK: - Non-hex keychain value

    func testNonHexPassphraseIsSentAsRawUTF8() async {
        let uuid = Self.uuid
        let rawPassphrase = "not-a-hex-passphrase!"
        let mock = CommandMock()

        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        }, oneShot: true)
        mock.add(.init(match: { $0 == "/usr/bin/security" && $1 == ["find-generic-password", "-s", uuid, "-a", uuid, "-w"] }) { _ in
            Self.result(0, output: rawPassphrase + "\n")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { _ in
            Self.result(0, output: "Unlocked and mounted APFS Volume")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: false, mountPoint: "/Volumes/DATA", uuid: uuid))
        }, oneShot: true)

        let succeeded = await Command.withExecutor(mock) {
            await Disk.mount(uuid)
        }

        XCTAssertTrue(succeeded)
        XCTAssertEqual(mock.invocations[3].stdin, Data(rawPassphrase.utf8))
    }

    // MARK: - Missing keychain entry

    func testMissingKeychainEntryFailsAndLogsNoSecrets() async {
        let uuid = Self.uuid
        let sentinel = "sensitive-keychain-diagnostic"
        let mock = CommandMock()
        let recorder = LogRecorder()

        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        })
        mock.add(.init(match: { executable, _ in executable == "/usr/bin/security" }) { _ in
            Self.result(44, errorOutput: sentinel)
        })

        let succeeded = await Command.withExecutor(mock) {
            await AppLogger.withSink({ recorder.record($0) }) {
                await Disk.mount(uuid)
            }
        }

        XCTAssertFalse(succeeded)
        XCTAssertFalse(mock.invocations.contains { $0.arguments.contains("unlockVolume") })
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertTrue(logs.contains("44"), "The keychain lookup status code should be logged")
        XCTAssertFalse(logs.contains(sentinel), "Keychain output must never appear in logs")
    }

    // MARK: - Unlock failure

    func testUnlockFailureReturnsFalseAndLogsStatusOnly() async {
        let uuid = Self.uuid
        let hex = "4142434445464748494A4B"
        let mock = CommandMock()
        let recorder = LogRecorder()

        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        }, oneShot: true)
        mock.add(.init(match: { executable, _ in executable == "/usr/bin/security" }) { _ in
            Self.result(0, output: hex + "\n")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { _ in
            Self.result(1, errorOutput: "Passphrase incorrect or user does not exist")
        })

        let succeeded = await Command.withExecutor(mock) {
            await AppLogger.withSink({ recorder.record($0) }) {
                await Disk.mount(uuid)
            }
        }

        XCTAssertFalse(succeeded)
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertTrue(logs.contains("(1)"))
        XCTAssertTrue(logs.contains("Passphrase incorrect or user does not exist"))
        XCTAssertFalse(logs.contains(hex))
    }

    // MARK: - Real process stdin pipe

    func testProcessCommandExecutorWritesBinaryStdinWithoutTruncation() async {
        let expected = Data([0x01, 0x00, 0x02, 0x00, 0x33, 0x00, 0x44, 0x00, 0x55, 0x00, 0x66, 0x00])
        let result = await ProcessCommandExecutor().run(executable: "/bin/cat", arguments: [], stdin: expected)
        XCTAssertEqual(result?.exitStatus, 0)
        XCTAssertEqual(result?.output, expected)
    }

    // MARK: - Hex decoding

    func testDecodePassphraseFallsBackToRawUTF8() {
        XCTAssertEqual(EncryptedVolumeKeychain.decodePassphrase("01000200"), Data([0x01, 0x00, 0x02, 0x00]))
        XCTAssertEqual(EncryptedVolumeKeychain.decodePassphrase("abc"), Data("abc".utf8))
        XCTAssertEqual(EncryptedVolumeKeychain.decodePassphrase("open sesame"), Data("open sesame".utf8))
    }

    // MARK: - Additional coverage: non-encrypted volume, mount point check, keychain fallback, encryption state

    func testPlainMountFailureDoesNotConsultKeychain() async {
        let uuid = Self.uuid
        let mock = CommandMock()
        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: false, mountPoint: "", uuid: uuid))
        })

        let succeeded = await Command.withExecutor(mock) {
            await Disk.mount(uuid)
        }

        XCTAssertFalse(succeeded)
        XCTAssertEqual(mock.invocations.map(\.arguments), [
            ["mount", uuid],
            ["info", "-plist", uuid],
        ])
        XCTAssertFalse(mock.invocations.contains { $0.executable == "/usr/bin/security" })
    }

    func testUnlockSucceedsButEmptyMountPointReturnsFalse() async {
        let uuid = Self.uuid
        let hex = "4142434445464748494A4B"
        let mock = CommandMock()
        let recorder = LogRecorder()

        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        }, oneShot: true)
        mock.add(.init(match: { executable, _ in executable == "/usr/bin/security" }) { _ in
            Self.result(0, output: hex + "\n")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { _ in
            Self.result(0, output: "Unlocked APFS Volume")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        }, oneShot: true)

        let succeeded = await Command.withExecutor(mock) {
            await AppLogger.withSink({ recorder.record($0) }) {
                await Disk.mount(uuid)
            }
        }

        XCTAssertFalse(succeeded)
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertTrue(logs.contains("has no mount point"))
        XCTAssertFalse(logs.contains(hex))
    }

    func testKeychainLabelDescriptionFallback() async {
        let uuid = Self.uuid
        let bytes: [UInt8] = [0x11, 0x00, 0x22, 0x00, 0x33, 0x00]
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        let mock = CommandMock()

        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        }, oneShot: true)
        mock.add(.init(match: { $0 == "/usr/bin/security" && $1 == ["find-generic-password", "-s", uuid, "-a", uuid, "-w"] }) { _ in
            Self.result(44, errorOutput: "The specified item could not be found in the keychain")
        })
        mock.add(.init(match: { $0 == "/usr/bin/security" && $1 == ["find-generic-password", "-l", Self.volumeName, "-D", "Encrypted Volume Password", "-w"] }) { _ in
            Self.result(0, output: hex + "\n")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { stdin in
            XCTAssertEqual(stdin, Data(bytes))
            return Self.result(0, output: "Unlocked and mounted APFS Volume")
        })
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: false, mountPoint: "/Volumes/DATA", uuid: uuid))
        }, oneShot: true)

        let succeeded = await Command.withExecutor(mock) {
            await Disk.mount(uuid)
        }

        XCTAssertTrue(succeeded)
        XCTAssertEqual(mock.invocations[2].arguments, ["find-generic-password", "-s", uuid, "-a", uuid, "-w"])
        XCTAssertEqual(mock.invocations[3].arguments, ["find-generic-password", "-l", Self.volumeName, "-D", "Encrypted Volume Password", "-w"])
        XCTAssertEqual(mock.invocations[4].stdin, Data(bytes))
    }

    func testIsEncryptedLockedWithFileVaultOnlyPlist() {
        let uuid = Self.uuid
        let fileVaultOnly = Self.plist("""
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>VolumeName</key><string>\(Self.volumeName)</string>
            <key>MountPoint</key><string></string>
            <key>FileVault</key><true/>
            <key>Locked</key><true/>
            """)
        let info = Disk.parseInfo(fileVaultOnly)
        XCTAssertNil(info?.encryption)
        XCTAssertEqual(info?.fileVault, true)
        XCTAssertEqual(info?.locked, true)
        XCTAssertTrue(info?.isEncryptedLocked == true)
        XCTAssertFalse(info?.isMounted == true)

        let encryptionOnly = Self.plist("""
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>MountPoint</key><string></string>
            <key>Encryption</key><true/>
            <key>Locked</key><true/>
            """)
        XCTAssertTrue(Disk.parseInfo(encryptionOnly)?.isEncryptedLocked == true)

        let unencryptedLocked = Self.plist("""
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>MountPoint</key><string></string>
            <key>FileVault</key><false/>
            <key>Encryption</key><false/>
            <key>Locked</key><true/>
            """)
        XCTAssertFalse(Disk.parseInfo(unencryptedLocked)?.isEncryptedLocked == true)
    }

    // MARK: - Helpers

    private func addMountFailure(to mock: CommandMock, uuid: String) {
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["mount", uuid] }) { _ in
            Self.result(1, errorOutput: Self.lockedError)
        })
    }

    private static func result(_ exitStatus: Int32, output: String = "", errorOutput: String = "") -> CommandResult {
        CommandResult(exitStatus: exitStatus, output: Data(output.utf8), errorOutput: errorOutput)
    }

    private static func result(_ exitStatus: Int32, output: Data, errorOutput: String = "") -> CommandResult {
        CommandResult(exitStatus: exitStatus, output: output, errorOutput: errorOutput)
    }

    private static func infoPlist(locked: Bool, mountPoint: String, uuid: String) -> Data {
        plist("""
            <key>DeviceIdentifier</key><string>disk5s2</string>
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>VolumeName</key><string>\(Self.volumeName)</string>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>FileVault</key><\(locked ? "true" : "false")/>
            <key>Encryption</key><\(locked ? "true" : "false")/>
            <key>Locked</key><\(locked ? "true" : "false")/>
            <key>APFSPhysicalStores</key>
            <array><dict><key>APFSPhysicalStore</key><string>disk4s2</string></dict></array>
            """)
    }

    private static func plist(_ body: String) -> Data {
        Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>\(body)</dict></plist>
            """.utf8)
    }
}

private struct Invocation: Equatable, Sendable {
    let executable: String
    let arguments: [String]
    let stdin: Data?
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String]())

    func record(_ message: String) {
        lock.withLock { $0.append(message) }
    }

    var messages: [String] {
        lock.withLock { $0 }
    }
}

private final class CommandMock: CommandExecuting, @unchecked Sendable {
    struct Response {
        let match: @Sendable (String, [String]) -> Bool
        let handle: @Sendable (Data?) -> CommandResult?
        let oneShot: Bool

        init(
            match: @escaping @Sendable (String, [String]) -> Bool,
            handle: @escaping @Sendable (Data?) -> CommandResult?,
            oneShot: Bool = false
        ) {
            self.match = match
            self.handle = handle
            self.oneShot = oneShot
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: (responses: [Response](), calls: [Invocation]()))

    func add(_ response: Response, oneShot: Bool = false) {
        let response = oneShot ? Response(match: response.match, handle: response.handle, oneShot: true) : response
        lock.withLock { $0.responses.append(response) }
    }

    func run(executable: String, arguments: [String], stdin: Data?) async -> CommandResult? {
        let response = lock.withLock { state -> Response? in
            state.calls.append(Invocation(executable: executable, arguments: arguments, stdin: stdin))
            guard let index = state.responses.firstIndex(where: { $0.match(executable, arguments) }) else {
                return nil
            }
            let matched = state.responses[index]
            if matched.oneShot {
                state.responses.remove(at: index)
            }
            return matched
        }
        guard let response else {
            return CommandResult(exitStatus: 99, output: Data(), errorOutput: "unexpected command: \(executable) \(arguments)")
        }
        return response.handle(stdin)
    }

    var invocations: [Invocation] {
        lock.withLock { $0.calls }
    }
}

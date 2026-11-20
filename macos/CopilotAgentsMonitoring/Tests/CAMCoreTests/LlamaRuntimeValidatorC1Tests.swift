import Darwin
import Foundation
import XCTest
@testable import CAMCore

// Synthetic header bytes and disposable filesystem layouts only. No dynamic
// load, executable, actual signature, upstream archive or ABI is exercised.
final class LlamaRuntimeValidatorC1Tests: XCTestCase {
    func testValidateAcceptsPrivateSyntheticFrameworkLayoutAndValidPlist() throws {
        let home = try SyntheticHome(createRoots: false)
        let layout = try SyntheticRuntimeLayout(home: home)
        XCTAssertEqual(try Data(contentsOf: layout.binary).count, 4_096)
        XCTAssertNil(LlamaRuntimeValidator.validate(contentsDirectory: layout.contents))
    }

    func testValidateDistinguishesMissingFrameworkFromMissingInternalComponent() throws {
        let home = try SyntheticHome(createRoots: false)
        let contents = try home.directory("Contents")
        XCTAssertEqual(LlamaRuntimeValidator.validate(contentsDirectory: contents), .notIncluded)
        try home.directory("Contents/Frameworks")
        XCTAssertEqual(LlamaRuntimeValidator.validate(contentsDirectory: contents), .notIncluded)
        let layout = try SyntheticRuntimeLayout(home: home)
        try FileManager.default.removeItem(at: layout.version)
        XCTAssertEqual(LlamaRuntimeValidator.validate(contentsDirectory: contents), .unsafeLayout)
    }

    func testValidateRejectsLinksUnsafeModesFileKindsSizesMinimumAndPlistAtTheirOwnGates() throws {
        typealias Case = (String, LlamaRuntimeProblem, (SyntheticRuntimeLayout) throws -> Void)
        var cases: [Case] = [
            ("linked framework directory", .unsafeLayout, { try $0.replaceWithLink($0.frameworks) }),
            ("linked binary", .unsafeFile, { try $0.replaceWithLink($0.binary) }),
            ("linked plist", .invalidInfoPlist, { try $0.replaceWithLink($0.plist) }),
            ("linked plist directory", .invalidInfoPlist, { try $0.replaceWithLink($0.resources) }),
            ("hard-linked binary", .unsafeFile, {
                try FileManager.default.linkItem(at: $0.binary, to: $0.contents.appendingPathComponent("binary-hardlink"))
            }),
            ("subminimum binary size", .unsafeFile, { try $0.writeBinary(Data(repeating: 0, count: 4_095), pad: false) }),
            ("wrong OS minimum", .wrongMinimumOS, { try $0.writeBinary(SyntheticMachO(minimum: 0x000D_0200).data) }),
            ("binary is a directory", .unsafeFile, {
                try FileManager.default.removeItem(at: $0.binary)
                try FileManager.default.createDirectory(at: $0.binary, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }),
            ("binary is a FIFO (nonblocking)", .unsafeFile, {
                try FileManager.default.removeItem(at: $0.binary)
                guard mkfifo($0.binary.path, 0o600) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }),
            ("wrong plist identifier", .invalidInfoPlist, { try $0.writePlist(id: "synthetic.wrong") }),
            ("wrong plist package type", .invalidInfoPlist, { try $0.writePlist(packageType: "APPL") }),
            ("wrong plist value type", .invalidInfoPlist, {
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": 123], format: .binary, options: 0)
                    .write(to: $0.plist)
            }),
            ("oversized plist", .invalidInfoPlist, {
                try Data(repeating: 32, count: LlamaRuntimeValidator.maxInfoPlistBytes + 1).write(to: $0.plist)
            })
        ]
        for mode in [0o775, 0o757] {
            cases.append(("writable component \(mode)", .unsafeLayout, {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: $0.version.path)
            }))
            cases.append(("writable binary \(mode)", .unsafeFile, {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: $0.binary.path)
            }))
        }
        for (name, expected, corrupt) in cases {
            let home = try SyntheticHome(createRoots: false)
            let layout = try SyntheticRuntimeLayout(home: home)
            XCTAssertNil(LlamaRuntimeValidator.validate(contentsDirectory: layout.contents), "valid baseline: \(name)")
            try corrupt(layout)
            XCTAssertEqual(LlamaRuntimeValidator.validate(contentsDirectory: layout.contents), expected, name)
        }
    }

    func testThinARM64DylibWithPinnedIdentityMacOS133AndSignatureCommandPassesInspection() {
        XCTAssertNil(LlamaRuntimeValidator.inspect(machO: SyntheticMachO().data))
        XCTAssertEqual(LlamaRuntimePin.minimumMacOSEncoded, 0x000D_0300)
        XCTAssertEqual(LlamaRuntimePin.minimumMacOS.majorVersion, 13)
        XCTAssertEqual(LlamaRuntimePin.minimumMacOS.minorVersion, 3)
        XCTAssertEqual(LlamaRuntimePin.installName, "@rpath/llama.framework/Versions/Current/llama")
    }

    func testFatIntelWrongMagicAndNonDylibAreRejected() {
        for magic in LlamaRuntimeValidator.fatMagics {
            XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(magic: magic).data), .wrongArchitecture)
        }
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(cpu: 0x0100_0007).data), .wrongArchitecture)
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(magic: 0xFEED_FACE).data),
                       .invalidBinary("not a 64-bit Mach-O"))
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(fileType: 2).data),
                       .invalidBinary("not a dynamic library"))
    }

    func testMinimumVersionPlatformLegacyVersionAndDuplicateMinimumFailClosed() {
        let wrongMinimums: [UInt32] = [0x000D_0000, 0x000D_0200, 0x000D_0301, 0x000E_0000]
        for minimum in wrongMinimums {
            XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(minimum: minimum).data), .wrongMinimumOS)
        }
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(platform: 2).data), .wrongMinimumOS)
        for extra in [SyntheticMachO.words([0x24, 16, 0x000D_0300, 0]),
                      SyntheticMachO.buildVersion(minimum: 0x000D_0300, platform: 1)] {
            XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(extra: [extra]).data), .wrongMinimumOS)
        }
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(includeMinimum: false).data), .wrongMinimumOS)
    }

    func testOnlySingleExactInstallNameAndPresentSignatureCommandAreAccepted() {
        for name in ["/usr/lib/llama.dylib", "@loader_path/llama", "@rpath/llama.framework/llama", "../llama", ""] {
            XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(identity: name).data), .wrongInstallName)
        }
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(includeIdentity: false).data), .wrongInstallName)
        let duplicate = SyntheticMachO.namedCommand(0xD, name: LlamaRuntimePin.installName)
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(extra: [duplicate]).data), .wrongInstallName)
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(includeSignature: false).data),
                       .invalidBinary("not code signed"))
    }

    func testAbsoluteSystemDependenciesOnlyAndRpathsCannotAuthorizeRelativeOrForeignDependencies() {
        let system = ["/usr/lib/libc++.1.dylib", "/System/Library/Frameworks/Metal.framework/Versions/A/Metal"]
        for command in LlamaRuntimeValidator.dependencyCommands {
            for name in system {
                XCTAssertNil(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(extra: [
                    SyntheticMachO.namedCommand(command, name: name)
                ]).data))
            }
            for name in ["@rpath/libggml.dylib", "@loader_path/llama", "libSystem.dylib",
                         "/tmp/libggml.dylib", "/usr/lib/../local/libevil.dylib", "/usr/lib/./libSystem.dylib",
                         "/usr/library/libevil.dylib", "/System/Library/FrameworksEvil/evil"] {
                let rpath = SyntheticMachO.rpath("/tmp/synthetic")
                XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(extra: [
                    rpath, SyntheticMachO.namedCommand(command, name: name)
                ]).data), .unexpectedDependency, name)
            }
        }
        // inspect has no standalone rpath allowlist; this test proves only
        // that a supplied rpath cannot bypass its dependency path allowlist.
    }

    func testTruncatedHeadersOutOfBoundsCountsAndMalformedCommandsAndNamesAreRejected() {
        let valid = SyntheticMachO().data
        for count in 0..<32 {
            XCTAssertNotNil(LlamaRuntimeValidator.inspect(machO: Data(valid.prefix(count))), "prefix \(count)")
        }
        for (offset, value) in [(16, UInt32(1_025)), (20, UInt32(65_536)), (20, UInt32.max)] {
            var bytes = valid
            bytes.replaceSubrange(offset..<offset + 4, with: SyntheticMachO.words([value]))
            XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: bytes), .invalidBinary("load commands out of bounds"))
        }
        let malformedSizes: [UInt32] = [0, 7, 9, 0xFFFF_FFF8]
        for size in malformedSizes {
            let malformedRpath = SyntheticMachO.words([0x8000_001C, size])
            XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(extra: [malformedRpath]).data),
                           .invalidBinary("malformed load command"))
        }
        var identity = SyntheticMachO.namedCommand(0xD, name: LlamaRuntimePin.installName)
        identity.replaceSubrange(8..<12, with: SyntheticMachO.words([UInt32(identity.count)]))
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(includeIdentity: false, extra: [identity]).data),
                       .wrongInstallName)
        var unterminated = SyntheticMachO.namedCommand(0xD, name: "synthetic")
        unterminated.replaceSubrange(24..<unterminated.count, with: Data(repeating: 0xFF, count: unterminated.count - 24))
        XCTAssertEqual(LlamaRuntimeValidator.inspect(machO: SyntheticMachO(includeIdentity: false, extra: [unterminated]).data),
                       .wrongInstallName)
    }
}

private struct SyntheticRuntimeLayout {
    let contents: URL
    let frameworks: URL
    let version: URL
    let resources: URL
    let binary: URL
    let plist: URL

    init(home: SyntheticHome) throws {
        contents = home.path("Contents")
        frameworks = contents.appendingPathComponent("Frameworks")
        binary = LlamaRuntimeValidator.binaryURL(contentsDirectory: contents)
        version = binary.deletingLastPathComponent()
        resources = version.appendingPathComponent("Resources")
        plist = resources.appendingPathComponent("Info.plist")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        for path in [contents, frameworks, frameworks.appendingPathComponent("llama.framework"),
                     version.deletingLastPathComponent(), version, resources] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        try writeBinary(SyntheticMachO().data)
        try writePlist()
    }

    func writeBinary(_ header: Data, pad: Bool = true) throws {
        var data = header
        if pad, header.count < 4_096 { data.append(Data(repeating: 0, count: 4_096 - header.count)) }
        try data.write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    }

    func writePlist(id: String = LlamaRuntimePin.bundleIdentifier, packageType: String = "FMWK") throws {
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": id, "CFBundleExecutable": "llama", "CFBundlePackageType": packageType
        ], format: .binary, options: 0).write(to: plist)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plist.path)
    }

    func replaceWithLink(_ path: URL) throws {
        let target = contents.appendingPathComponent("synthetic-link-target")
        try FileManager.default.moveItem(at: path, to: target)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
    }
}

private struct SyntheticMachO {
    let data: Data

    init(
        magic: UInt32 = 0xFEED_FACF, cpu: UInt32 = 0x0100_000C, fileType: UInt32 = 6,
        identity: String = LlamaRuntimePin.installName, minimum: UInt32 = 0x000D_0300,
        platform: UInt32 = 1, includeIdentity: Bool = true, includeMinimum: Bool = true,
        includeSignature: Bool = true, extra: [Data] = []
    ) {
        var commands: [Data] = []
        if includeIdentity { commands.append(Self.namedCommand(0xD, name: identity)) }
        if includeMinimum { commands.append(Self.buildVersion(minimum: minimum, platform: platform)) }
        if includeSignature { commands.append(Self.words([0x1D, 16, 4_096, 16])) }
        commands += extra
        data = Self.words([magic, cpu, 0, fileType, UInt32(commands.count),
                           UInt32(commands.reduce(0) { $0 + $1.count }), 0, 0])
            + commands.reduce(Data(), +)
    }

    static func words(_ values: [UInt32]) -> Data {
        Data(values.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } })
    }
    static func buildVersion(minimum: UInt32, platform: UInt32) -> Data {
        words([0x32, 24, platform, minimum, 0x001B_0200, 0])
    }
    static func namedCommand(_ command: UInt32, name: String) -> Data {
        let size = (24 + name.utf8.count + 1 + 7) / 8 * 8
        var bytes = words([command, UInt32(size), 24, 0, 0, 0]) + Data(name.utf8)
        bytes.append(Data(repeating: 0, count: size - bytes.count))
        return bytes
    }
    static func rpath(_ path: String) -> Data {
        let size = (12 + path.utf8.count + 1 + 7) / 8 * 8
        var bytes = words([0x8000_001C, UInt32(size), 12]) + Data(path.utf8)
        bytes.append(Data(repeating: 0, count: size - bytes.count))
        return bytes
    }
}

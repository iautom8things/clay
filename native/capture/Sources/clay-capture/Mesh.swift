import Foundation
import ModelIO

enum Mesh {
    static func load(_ url: URL) throws -> MDLAsset {
        let ext = url.pathExtension.lowercased()
        guard MDLAsset.canImportFileExtension(ext) else {
            throw CLIError("ModelIO cannot import .\(ext) files")
        }
        let asset = MDLAsset(url: url)
        guard asset.count > 0 else { throw CLIError("no objects found in \(url.path)") }
        return asset
    }

    /// Axis-aligned extent in the asset's own units.
    static func extent(_ asset: MDLAsset) -> [Double] {
        let box = asset.boundingBox
        let size = box.maxBounds - box.minBounds
        return [Double(size.x), Double(size.y), Double(size.z)]
    }

    /// USD stores its unit in layer metadata; ModelIO ignores it, so ask usdcat.
    /// Returns nil for formats without a unit or when metersPerUnit is not authored.
    static func metersPerUnit(_ url: URL) -> Double? {
        guard ["usdz", "usd", "usda", "usdc"].contains(url.pathExtension.lowercased()) else {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/usdcat")
        process.arguments = ["--layerMetadata", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard let match = text.firstMatch(of: #/metersPerUnit\s*=\s*([0-9.eE+-]+)/#) else { return nil }
        return Double(match.1)
    }

    static func unitName(_ metersPerUnit: Double?) -> String {
        switch metersPerUnit {
        case 1: "m"
        case 0.01: "cm"
        case 0.001: "mm"
        default: "unknown"
        }
    }

    static func convert(input: URL, output: URL) throws -> [String: Any] {
        let ext = output.pathExtension.lowercased()
        guard MDLAsset.canExportFileExtension(ext) else {
            throw CLIError("ModelIO cannot export .\(ext) files on this system (try .obj, .ply, .stl or .usdc)")
        }
        let asset = try load(input)
        // Textures inside a usdz would otherwise be dropped from the OBJ's material.
        asset.loadTextures()
        try? FileManager.default.removeItem(at: output)
        try asset.export(to: output)

        let mpu = metersPerUnit(input)
        var fields: [String: Any] = [
            "output": output.path,
            "unit": unitName(mpu),
            "extent": extent(asset).map { Events.number($0) },
        ]
        if let mpu {
            fields["meters_per_unit"] = mpu
            fields["bbox_m"] = extent(asset).map { Events.number($0 * mpu) }
        }
        return fields
    }
}

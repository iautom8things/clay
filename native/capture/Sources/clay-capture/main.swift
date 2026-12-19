import Foundation
import RealityKit

let usage = """
usage:
  clay-capture reconstruct --input <image dir> --output <file.usdz|file.obj>
      [--detail preview|reduced|medium|full|raw] [--ordering unordered|sequential] [--masking on|off]
  clay-capture convert --input <mesh.usdz|.usd|.obj|.ply|.abc|.stl> --output <mesh.obj|.ply|.stl|.usdc>
"""

/// Parses `--key value` pairs; every flag takes exactly one value.
func parseFlags(_ args: ArraySlice<String>) throws -> [String: String] {
    var flags: [String: String] = [:]
    var rest = args
    while let key = rest.popFirst() {
        guard key.hasPrefix("--"), let value = rest.popFirst() else {
            throw CLIError("expected --flag value, got '\(key)'\n\(usage)")
        }
        flags[String(key.dropFirst(2))] = value
    }
    return flags
}

func absoluteURL(_ path: String?, flag: String) throws -> URL {
    guard let path else { throw CLIError("missing --\(flag)\n\(usage)") }
    return URL(fileURLWithPath: path).standardized
}

func reconstructOptions(_ flags: [String: String]) throws -> ReconstructOptions {
    var options = ReconstructOptions(
        input: try absoluteURL(flags["input"], flag: "input"),
        output: try absoluteURL(flags["output"], flag: "output"))
    guard ["usdz", "obj"].contains(options.output.pathExtension.lowercased()) else {
        throw CLIError("--output must end in .usdz or .obj")
    }
    let details: [String: PhotogrammetrySession.Request.Detail] =
        ["preview": .preview, "reduced": .reduced, "medium": .medium, "full": .full, "raw": .raw]
    if let name = flags["detail"] {
        guard let detail = details[name] else { throw CLIError("unknown --detail \(name)") }
        options.detail = detail
    }
    switch flags["ordering"] {
    case nil, "unordered": options.ordering = .unordered
    case "sequential": options.ordering = .sequential
    case let other?: throw CLIError("unknown --ordering \(other)")
    }
    switch flags["masking"] {
    case nil, "on": options.masking = true
    case "off": options.masking = false
    case let other?: throw CLIError("unknown --masking \(other)")
    }
    return options
}

let args = CommandLine.arguments.dropFirst()
do {
    let flags = try parseFlags(args.dropFirst())
    switch args.first {
    case "reconstruct":
        Events.emit("done", try await Reconstruct.run(reconstructOptions(flags)))
    case "convert":
        let input = try absoluteURL(flags["input"], flag: "input")
        guard FileManager.default.fileExists(atPath: input.path) else { throw CLIError("no such file \(input.path)") }
        Events.emit("done", try Mesh.convert(input: input, output: try absoluteURL(flags["output"], flag: "output")))
    default:
        throw CLIError(usage)
    }
} catch {
    Events.fail("\(error)")
}

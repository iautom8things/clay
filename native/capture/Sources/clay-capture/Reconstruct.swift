import Foundation
import RealityKit

struct ReconstructOptions {
    var input: URL
    var output: URL
    var detail: PhotogrammetrySession.Request.Detail = .medium
    var ordering: PhotogrammetrySession.Configuration.SampleOrdering = .unordered
    var masking = true
}

enum Reconstruct {
    static let imageExtensions: Set = ["jpg", "jpeg", "png", "heic"]

    static func run(_ options: ReconstructOptions) async throws -> [String: Any] {
        guard PhotogrammetrySession.isSupported else {
            throw CLIError("Object Capture is not supported on this Mac (needs Apple silicon or a GPU with ray tracing)")
        }
        let images = try FileManager.default.contentsOfDirectory(atPath: options.input.path)
            .filter { imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
        guard !images.isEmpty else { throw CLIError("no jpg/jpeg/png/heic images in \(options.input.path)") }
        Events.log("reconstructing from \(images.count) images")

        var config = PhotogrammetrySession.Configuration()
        config.sampleOrdering = options.ordering
        config.featureSensitivity = .normal
        config.isObjectMaskingEnabled = options.masking

        // For .obj, the session writes OBJ + MTL + textures when given a directory.
        let wantsObj = options.output.pathExtension.lowercased() == "obj"
        let fm = FileManager.default
        let parent = options.output.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let target = wantsObj
            ? parent.appendingPathComponent(".\(options.output.lastPathComponent).tmp", isDirectory: true)
            : options.output
        try? fm.removeItem(at: target)
        if wantsObj { try fm.createDirectory(at: target, withIntermediateDirectories: true) }

        let session = try PhotogrammetrySession(input: options.input, configuration: config)
        try session.process(requests: [.modelFile(url: target, detail: options.detail)])

        var progress = Progress()
        for try await output in session.outputs {
            switch output {
            case .requestProgress(_, let fraction):
                progress.update(fraction: fraction)
            case .requestProgressInfo(_, let info):
                progress.update(stage: info.processingStage.map { "\($0)" })
            case .invalidSample(let id, let reason):
                Events.emit("warning", ["message": "invalid sample \(id): \(reason)"])
            case .skippedSample(let id):
                Events.emit("warning", ["message": "skipped sample \(id)"])
            case .automaticDownsampling:
                Events.emit("warning", ["message": "images downsampled to fit memory"])
            case .stitchingIncomplete:
                Events.emit("warning", ["message": "not all images could be stitched into one model"])
            case .requestError(_, let error):
                throw CLIError("reconstruction failed: \(error.localizedDescription)")
            case .processingCancelled:
                throw CLIError("reconstruction cancelled")
            case .requestComplete, .inputComplete:
                break
            case .processingComplete:
                return try finish(options: options, produced: target, wantsObj: wantsObj)
            @unknown default:
                break
            }
        }
        throw CLIError("session ended without completing")
    }

    /// Moves directory-mode OBJ output next to the requested path and reports its size.
    private static func finish(options: ReconstructOptions, produced: URL, wantsObj: Bool) throws -> [String: Any] {
        let fm = FileManager.default
        var mesh = produced
        if wantsObj {
            let parent = options.output.deletingLastPathComponent()
            for name in try fm.contentsOfDirectory(atPath: produced.path) {
                let src = produced.appendingPathComponent(name)
                let dst = name.lowercased().hasSuffix(".obj")
                    ? options.output
                    : parent.appendingPathComponent(name)
                try? fm.removeItem(at: dst)
                try fm.moveItem(at: src, to: dst)
            }
            try fm.removeItem(at: produced)
            mesh = options.output
        }
        guard fm.fileExists(atPath: mesh.path) else { throw CLIError("session reported success but \(mesh.path) is missing") }
        // Object Capture works in meters; trust authored USD metadata when present.
        let scale = Mesh.metersPerUnit(mesh) ?? 1
        return ["output": mesh.path, "bbox_m": Mesh.extent(try Mesh.load(mesh)).map { Events.number($0 * scale) }]
    }
}

/// Throttles progress lines to ~2/sec, but always reports a stage change.
private struct Progress {
    var fraction = 0.0
    var stage: String?
    var lastEmit = Date.distantPast

    mutating func update(fraction: Double? = nil, stage: String? = nil) {
        let stageChanged = stage != nil && stage != self.stage
        if let fraction { self.fraction = fraction }
        if let stage { self.stage = stage }
        guard stageChanged || Date().timeIntervalSince(lastEmit) >= 0.5 else { return }
        lastEmit = Date()
        Events.emit("progress", ["fraction": Events.number(self.fraction, places: 3), "stage": self.stage ?? "processing"])
    }
}

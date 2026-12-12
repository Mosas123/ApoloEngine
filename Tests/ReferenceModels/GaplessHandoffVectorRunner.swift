import Foundation

// Temporary standalone R1 entrypoint. It is outside every SwiftPM target and
// must be compiled only with the two isolated reference files named below.

enum G5RunnerError: Error, CustomStringConvertible {
    case usage
    case vectorPathIsNotARegularFile
    case invalidVectorFileSize(Int)

    var description: String {
        switch self {
        case .usage:
            return "usage: g5-reference <gapless_handoff_v3_1.json>"
        case .vectorPathIsNotARegularFile:
            return "vector path must be one regular local file"
        case let .invalidVectorFileSize(size):
            return "vector file size must be within 1...1048576 bytes; got \(size)"
        }
    }
}

@main
struct G5VectorRunner {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            throw G5RunnerError.usage
        }

        let vectorURL = URL(
            fileURLWithPath: CommandLine.arguments[1],
            isDirectory: false
        ).standardizedFileURL
        let attributes = try FileManager.default.attributesOfItem(
            atPath: vectorURL.path
        )
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw G5RunnerError.vectorPathIsNotARegularFile
        }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? -1
        guard (1 ... 1_048_576).contains(size) else {
            throw G5RunnerError.invalidVectorFileSize(size)
        }

        let data = try Data(contentsOf: vectorURL, options: [.mappedIfSafe])
        let report = try G5VectorHarness.validate(data: data)
        print(
            "G5 R1 Swift reference: PASS "
                + "(schema \(report.schemaVersion), "
                + "contract \(report.contractVersion), "
                + "\(report.observations) observations)"
        )
    }
}

import Foundation

public enum SafetensorsError: Error, LocalizedError {
    case fileTooSmall
    case invalidHeader
    case missingTensor(String)
    case unexpectedShape(name: String, expected: [Int], actual: [Int])
    case unsupportedDType(name: String, dtype: String)
    case outOfBounds(name: String)

    public var errorDescription: String? {
        switch self {
        case .fileTooSmall:
            return "Safetensors file is too small."
        case .invalidHeader:
            return "Failed to parse safetensors JSON header."
        case .missingTensor(let name):
            return "Missing tensor in safetensors: \(name)"
        case .unexpectedShape(let name, let expected, let actual):
            return "Unexpected shape for \(name): expected \(expected), got \(actual)"
        case .unsupportedDType(let name, let dtype):
            return "Unsupported dtype for \(name): \(dtype)"
        case .outOfBounds(let name):
            return "Tensor data range out of bounds: \(name)"
        }
    }
}

public struct TensorMeta: Sendable {
    public let dtype: String
    public let shape: [Int]
    public let dataStart: Int
    public let dataEnd: Int

    public var elementCount: Int {
        shape.reduce(1, *)
    }
}

/// Memory-mapped Safetensors reader optimized for BF16/F32 weight loading.
/// Keeps the underlying file memory-mapped so large lookup tables (like Engram's 33.5 MB BF16 tables)
/// can be read on demand with zero heap duplication.
public final class SafetensorsFile: @unchecked Sendable {
    public let data: Data
    public let payloadBaseOffset: Int
    public let tensors: [String: TensorMeta]

    public init(url: URL) throws {
        let mapped = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard mapped.count >= 8 else {
            throw SafetensorsError.fileTooSmall
        }

        let headerLength: Int = mapped.withUnsafeBytes { raw in
            let lenLE = raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
            return Int(UInt64(littleEndian: lenLE))
        }
        let headerStart = 8
        let headerEnd = headerStart + headerLength
        guard headerLength > 0, headerEnd <= mapped.count else {
            throw SafetensorsError.invalidHeader
        }

        let headerData = mapped.subdata(in: headerStart..<headerEnd)
        guard let rawJSON = try JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            throw SafetensorsError.invalidHeader
        }

        var parsed: [String: TensorMeta] = [:]
        parsed.reserveCapacity(rawJSON.count)

        for (key, value) in rawJSON {
            if key == "__metadata__" { continue }
            guard
                let dict = value as? [String: Any],
                let dtype = dict["dtype"] as? String,
                let shape = dict["shape"] as? [Int],
                let offsets = dict["data_offsets"] as? [Int],
                offsets.count == 2
            else {
                throw SafetensorsError.invalidHeader
            }
            let start = offsets[0]
            let end = offsets[1]
            guard start >= 0, end >= start, headerEnd + end <= mapped.count else {
                throw SafetensorsError.outOfBounds(name: key)
            }
            parsed[key] = TensorMeta(dtype: dtype, shape: shape, dataStart: start, dataEnd: end)
        }

        self.data = mapped
        self.payloadBaseOffset = headerEnd
        self.tensors = parsed
    }

    public func meta(for name: String, expectedShape: [Int]? = nil) throws -> TensorMeta {
        guard let info = tensors[name] else {
            throw SafetensorsError.missingTensor(name)
        }
        if let expectedShape, info.shape != expectedShape {
            throw SafetensorsError.unexpectedShape(name: name, expected: expectedShape, actual: info.shape)
        }
        return info
    }

    /// Loads a BF16 or F32 tensor into a newly allocated `[Float]` array.
    public func loadFloatArray(name: String, expectedShape: [Int]? = nil) throws -> [Float] {
        let info = try meta(for: name, expectedShape: expectedShape)
        let count = info.elementCount
        var result = [Float](repeating: 0, count: count)
        try copyFloats(from: info, name: name, into: &result, destinationOffset: 0)
        return result
    }

    /// Concatenates multiple tensors along dimension 0 (row-wise packing, e.g. Q+K+V or Gate+Up)
    /// into a single contiguous `[Float]` buffer for single-call BLAS GEMV.
    public func loadPackedFloatArray(names: [String], expectedShapes: [[Int]]) throws -> [Float] {
        precondition(names.count == expectedShapes.count)
        var infos: [TensorMeta] = []
        var totalCount = 0
        for (name, shape) in zip(names, expectedShapes) {
            let info = try meta(for: name, expectedShape: shape)
            infos.append(info)
            totalCount += info.elementCount
        }

        var result = [Float](repeating: 0, count: totalCount)
        var offset = 0
        for (name, info) in zip(names, infos) {
            try copyFloats(from: info, name: name, into: &result, destinationOffset: offset)
            offset += info.elementCount
        }
        return result
    }

    private func copyFloats(
        from info: TensorMeta,
        name: String,
        into destination: inout [Float],
        destinationOffset: Int
    ) throws {
        let count = info.elementCount
        let byteStart = payloadBaseOffset + info.dataStart
        let byteLength = info.dataEnd - info.dataStart

        switch info.dtype {
        case "BF16":
            guard byteLength == count * 2 else {
                throw SafetensorsError.outOfBounds(name: name)
            }
            data.withUnsafeBytes { raw in
                let srcBase = raw.baseAddress!.advanced(by: byteStart)
                destination.withUnsafeMutableBufferPointer { dstBuf in
                    let dstPtr = dstBuf.baseAddress!.advanced(by: destinationOffset)
                    for i in 0..<count {
                        let bf16 = UInt16(littleEndian: srcBase.loadUnaligned(fromByteOffset: i &* 2, as: UInt16.self))
                        dstPtr[i] = Float(bitPattern: UInt32(bf16) << 16)
                    }
                }
            }
        case "F32":
            guard byteLength == count * 4 else {
                throw SafetensorsError.outOfBounds(name: name)
            }
            data.withUnsafeBytes { raw in
                let srcBase = raw.baseAddress!.advanced(by: byteStart)
                destination.withUnsafeMutableBufferPointer { dstBuf in
                    let dstPtr = dstBuf.baseAddress!.advanced(by: destinationOffset)
                    for i in 0..<count {
                        let bits = UInt32(littleEndian: srcBase.loadUnaligned(fromByteOffset: i &* 4, as: UInt32.self))
                        dstPtr[i] = Float(bitPattern: bits)
                    }
                }
            }
        default:
            throw SafetensorsError.unsupportedDType(name: name, dtype: info.dtype)
        }
    }

    /// Reads a single row from a BF16 2D lookup table directly from memory-mapped pages into a Float slice.
    @inline(__always)
    public func readBF16Row(
        table: TensorMeta,
        row: Int,
        into destination: UnsafeMutablePointer<Float>
    ) {
        let cols = table.shape[1]
        let byteOffset = payloadBaseOffset + table.dataStart + (row &* cols &* 2)
        data.withUnsafeBytes { raw in
            let rowPtr = raw.baseAddress!.advanced(by: byteOffset)
            for c in 0..<cols {
                let bf16 = UInt16(littleEndian: rowPtr.loadUnaligned(fromByteOffset: c &* 2, as: UInt16.self))
                destination[c] = Float(bitPattern: UInt32(bf16) << 16)
            }
        }
    }
}

#if canImport(CoreML)
@preconcurrency import CoreML
import Foundation

@available(macOS 15.0, iOS 18.0, *)
extension SentenceEmbeddings {
    /// Decodes the model's `embeddings` output into one vector per input row.
    ///
    /// Only unambiguous sentence-embedding layouts are accepted: `[batch, dim]`, `[dim]` for a
    /// single row, or `[batch, 1, dim]` / `[batch, dim, 1]`. Anything else (for example
    /// `[batch, sequence, hidden]` token embeddings, or a different hidden size) throws instead of
    /// being reinterpreted. Non-finite values throw too, so a broken compute path cannot store NaNs.
    package static func decodeEmbeddings(
        _ embeddings: MLMultiArray,
        batchSize: Int,
        outputDimension: Int
    ) throws -> [[Float]] {
        guard batchSize > 0 else { return [] }
        let dataType = embeddings.dataType
        guard dataType == .float16 || dataType == .float32 else {
            throw OutputError.unsupportedDataType(rawValue: dataType.rawValue)
        }
        let shape = embeddings.shape.map(\.intValue)
        guard let layout = RowLayout(shape: shape, strides: embeddings.strides.map(\.intValue)),
              layout.rows == batchSize,
              layout.dimension == outputDimension
        else {
            throw OutputError.unexpectedShape(shape: shape, batchSize: batchSize, outputDimension: outputDimension)
        }

        let capacity = (layout.rows - 1) * layout.rowStride + (layout.dimension - 1) * layout.columnStride + 1
        if dataType == .float32 {
            let pointer = embeddings.dataPointer.bindMemory(to: Float.self, capacity: capacity)
            return try requireFinite((0..<layout.rows).map { row in
                let start = row * layout.rowStride
                if layout.columnStride == 1 {
                    return Array(UnsafeBufferPointer(start: pointer.advanced(by: start), count: layout.dimension))
                }
                return (0..<layout.dimension).map { pointer[start + $0 * layout.columnStride] }
            })
        }

        let bits = embeddings.dataPointer.bindMemory(to: UInt16.self, capacity: capacity)
        return try requireFinite((0..<layout.rows).map { row in
            let start = row * layout.rowStride
            return (0..<layout.dimension).map { floatFromFloat16Bits(bits[start + $0 * layout.columnStride]) }
        })
    }

    private static func requireFinite(_ rows: [[Float]]) throws -> [[Float]] {
        guard rows.allSatisfy({ $0.allSatisfy(\.isFinite) }) else {
            throw OutputError.nonFiniteValue
        }
        return rows
    }
}

/// Row/column geometry of an accepted sentence-embedding output layout.
private struct RowLayout {
    let rows: Int
    let dimension: Int
    let rowStride: Int
    let columnStride: Int

    init?(shape: [Int], strides: [Int]) {
        guard shape.count == strides.count else { return nil }
        switch shape.count {
        case 1:
            (rows, dimension, rowStride, columnStride) = (1, shape[0], 0, strides[0])
        case 2:
            (rows, dimension, rowStride, columnStride) = (shape[0], shape[1], strides[0], strides[1])
        case 3 where shape[1] == 1:
            (rows, dimension, rowStride, columnStride) = (shape[0], shape[2], strides[0], strides[2])
        case 3 where shape[2] == 1:
            (rows, dimension, rowStride, columnStride) = (shape[0], shape[1], strides[0], strides[1])
        default:
            return nil
        }
        guard rows > 0, dimension > 0 else { return nil }
    }
}

@inline(__always)
private func floatFromFloat16Bits(_ bits: UInt16) -> Float {
    let sign = UInt32(bits & 0x8000) << 16
    let exponent = UInt32((bits & 0x7C00) >> 10)
    let mantissa = UInt32(bits & 0x03FF)

    let resultBits: UInt32
    if exponent == 0 {
        if mantissa == 0 {
            resultBits = sign
        } else {
            var normalizedMantissa = mantissa
            var adjustedExponent: Int32 = -14
            while (normalizedMantissa & 0x0400) == 0 {
                normalizedMantissa <<= 1
                adjustedExponent -= 1
            }
            normalizedMantissa &= 0x03FF
            let exponentBits = UInt32(adjustedExponent + 127) << 23
            let mantissaBits = normalizedMantissa << 13
            resultBits = sign | exponentBits | mantissaBits
        }
    } else if exponent == 0x1F {
        let exponentBits = UInt32(0xFF) << 23
        let mantissaBits = mantissa << 13
        resultBits = sign | exponentBits | mantissaBits
    } else {
        let exponentBits = UInt32(Int32(exponent) - 15 + 127) << 23
        let mantissaBits = mantissa << 13
        resultBits = sign | exponentBits | mantissaBits
    }

    return Float(bitPattern: resultBits)
}
#endif // canImport(CoreML)

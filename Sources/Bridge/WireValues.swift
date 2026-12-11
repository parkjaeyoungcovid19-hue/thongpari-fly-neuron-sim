import Foundation

extension KeyedDecodingContainer {
    func lossy<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }

    /// Strict decoders: a nullable field must still be present (an explicit null),
    /// checked in the order given.
    func requirePresent(_ keys: Key...) throws {
        for k in keys where !contains(k) {
            throw DecodingError.keyNotFound(k, .init(codingPath: codingPath,
                                                     debugDescription: "\(k.stringValue) (nullable) must be present"))
        }
    }
}

func unit<T: BinaryFloatingPoint>(_ value: T) -> T { min(1, max(0, value)) }

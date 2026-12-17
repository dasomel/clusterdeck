import Foundation

/// The single place that configures JSON <-> Swift key mapping for the Rust core
/// (serde snake_case on the wire, camelCase in Swift).
///
/// Gotcha: `.convertFromSnakeCase` also rewrites the *keys of dictionary values*, which would
/// corrupt user data such as `SuggestedDnsZones.by_host` (hostnames) or `DnsApplyView.zone_records`
/// (zone names). We therefore use a custom strategy that leaves keys alone when the container being
/// coded is one of the dictionary-valued fields below. Enum raw values (e.g. `local_dns`) are values,
/// not keys, and are mapped explicitly with `String` raw values.
enum ClusterDeckJSON {
    /// camelCase property names whose values are `[String: _]` maps with arbitrary user keys.
    static let dictionaryFields: Set<String> = ["byHost", "zoneRecords"]

    static func snakeToCamel(_ key: String) -> String {
        guard key.contains("_") else { return key }
        var parts = key.split(separator: "_", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return key }
        let first = parts.removeFirst()
        return first + parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    static func camelToSnake(_ key: String) -> String {
        var out = ""
        for ch in key {
            if ch.isUppercase {
                out.append("_")
                out.append(contentsOf: ch.lowercased())
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func isDictionaryKey(_ path: [CodingKey]) -> Bool {
        guard path.count >= 2 else { return false }
        return dictionaryFields.contains(path[path.count - 2].stringValue)
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .custom { path in
            let last = path[path.count - 1]
            if isDictionaryKey(path) { return last }
            return AnyKey(snakeToCamel(last.stringValue))
        }
        return d
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.keyEncodingStrategy = .custom { path in
            let last = path[path.count - 1]
            if isDictionaryKey(path) { return last }
            return AnyKey(camelToSnake(last.stringValue))
        }
        return e
    }

    /// `null` / empty result bodies decode as `Void`-like; use `EmptyResult` for unit commands.
    static func decode<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        try decoder.decode(type, from: Data(json.utf8))
    }

    static func encodeToString<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}

struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(_ string: String) { stringValue = string; intValue = nil }
    init?(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { stringValue = String(intValue); self.intValue = intValue }
}

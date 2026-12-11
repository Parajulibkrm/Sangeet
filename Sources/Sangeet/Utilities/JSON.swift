import Foundation

enum JSON: Equatable, Sendable {
    case object([String: JSON])
    case array([JSON])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(data: Data) throws {
        try self.init(any: JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    init(any value: Any) {
        switch value {
        case let object as [String: Any]:
            self = .object(object.mapValues(JSON.init(any:)))
        case let array as [Any]:
            self = .array(array.map(JSON.init(any:)))
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        default:
            self = .null
        }
    }

    subscript(path: String...) -> JSON {
        path.reduce(self) { node, key in
            guard case let .object(object) = node else { return .null }
            return object[key] ?? .null
        }
    }

    subscript(index: Int) -> JSON {
        guard case let .array(array) = self, array.indices.contains(index) else { return .null }
        return array[index]
    }

    var object: [String: JSON] {
        guard case let .object(object) = self else { return [:] }
        return object
    }

    var array: [JSON] {
        guard case let .array(array) = self else { return [] }
        return array
    }

    var string: String? {
        guard case let .string(string) = self else { return nil }
        return string
    }

    var double: Double? {
        switch self {
        case let .number(number): number
        case let .string(string): Double(string)
        default: nil
        }
    }

    var int: Int? {
        self.double.flatMap { Int(exactly: $0.rounded(.towardZero)) }
    }

    var bool: Bool? {
        guard case let .bool(bool) = self else { return nil }
        return bool
    }

    var text: String? {
        if let simple = self["simpleText"].string {
            return simple
        }
        let runs = self["runs"].array.compactMap { $0["text"].string }
        return runs.isEmpty ? nil : runs.joined()
    }

    var exists: Bool {
        self != .null
    }

    var any: Any {
        switch self {
        case let .object(object): object.mapValues(\.any)
        case let .array(array): array.map(\.any)
        case let .string(string): string
        case let .number(number): number
        case let .bool(bool): bool
        case .null: NSNull()
        }
    }

    func data() throws -> Data {
        try JSONSerialization.data(withJSONObject: self.any, options: [.fragmentsAllowed, .sortedKeys])
    }

    func first(_ key: String) -> JSON? {
        switch self {
        case let .object(object):
            if let match = object[key] {
                return match
            }
            for sortedKey in object.keys.sorted() {
                if let found = object[sortedKey]?.first(key) {
                    return found
                }
            }
            return nil
        case let .array(array):
            for item in array {
                if let found = item.first(key) {
                    return found
                }
            }
            return nil
        default:
            return nil
        }
    }

    func all(_ key: String) -> [JSON] {
        var results: [JSON] = []
        self.collectAll(key, into: &results)
        return results
    }

    private func collectAll(_ key: String, into results: inout [JSON]) {
        switch self {
        case let .object(object):
            if let match = object[key] {
                results.append(match)
            }
            for sortedKey in object.keys.sorted() {
                object[sortedKey]?.collectAll(key, into: &results)
            }
        case let .array(array):
            for item in array {
                item.collectAll(key, into: &results)
            }
        default:
            break
        }
    }
}

extension JSON: ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral, ExpressibleByStringLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral
{
    init(dictionaryLiteral elements: (String, JSON)...) {
        self = .object(Dictionary(elements) { _, last in last })
    }

    init(arrayLiteral elements: JSON...) {
        self = .array(elements)
    }

    init(stringLiteral value: String) {
        self = .string(value)
    }

    init(integerLiteral value: Int) {
        self = .number(Double(value))
    }

    init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

struct Page<Item> {
    var items: [Item]
    var next: String?
}

extension Page: Sendable where Item: Sendable {}
extension Page: Equatable where Item: Equatable {}

public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue {
    public subscript(key: String) -> JSONValue? {
        guard case .object(let d) = self else { return nil }
        return d[key]
    }

    public var string: String? {
        guard case .string(let s) = self else { return nil }
        return s
    }

    public var int: Int? {
        guard case .number(let n) = self else { return nil }
        return Int(exactly: n)
    }

    public var array: [JSONValue]? {
        guard case .array(let a) = self else { return nil }
        return a
    }

    public var object: [String: JSONValue]? {
        guard case .object(let d) = self else { return nil }
        return d
    }
}

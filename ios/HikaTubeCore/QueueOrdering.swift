public enum QueueOrdering {
    public static func moveForDrop(_ id: String, onto target: String, in ids: [String]) -> [String] {
        guard id != target, let source = ids.firstIndex(of: id), let targetIndex = ids.firstIndex(of: target) else { return ids }
        var result = ids
        result.remove(at: source)
        guard let destination = result.firstIndex(of: target) else { return ids }
        result.insert(id, at: destination + (source < targetIndex ? 1 : 0))
        return result
    }

    public static func move(_ id: String, before target: String, in ids: [String]) -> [String] {
        guard id != target, let source = ids.firstIndex(of: id), ids.contains(target) else { return ids }
        var result = ids
        result.remove(at: source)
        guard let destination = result.firstIndex(of: target) else { return ids }
        result.insert(id, at: destination)
        return result
    }

    public static func moveToEnd(_ id: String, in ids: [String]) -> [String] {
        guard let index = ids.firstIndex(of: id), index != ids.count - 1 else { return ids }
        var result = ids
        result.remove(at: index)
        result.append(id)
        return result
    }

    public static func moveUp(_ id: String, in ids: [String]) -> [String] {
        guard let index = ids.firstIndex(of: id), index > 0 else { return ids }
        var result = ids
        result.swapAt(index, index - 1)
        return result
    }

    public static func moveDown(_ id: String, in ids: [String]) -> [String] {
        guard let index = ids.firstIndex(of: id), index + 1 < ids.count else { return ids }
        var result = ids
        result.swapAt(index, index + 1)
        return result
    }
}

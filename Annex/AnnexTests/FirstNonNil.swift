extension Sequence {
    /// The first value `transform` finds, calling it once per element.
    ///
    /// Use this to search a view tree. `lazy.compactMap(find).first` calls `find` twice for the element it returns, once
    /// to locate it and once to read it, so a recursive search doubles its work at every level: a view 20 levels down
    /// takes two million calls.
    func firstNonNil<Result>(_ transform: (Element) throws -> Result?) rethrows -> Result? {
        for element in self { if let result = try transform(element) { return result } }
        return nil
    }
}

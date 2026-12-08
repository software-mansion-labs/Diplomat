/// Self-test state that one section sets and later sections read. Reading it before it
/// is set traps.
@propertyWrapper
struct Late<Value> {
    private var value: Value?

    init() {}

    var wrappedValue: Value {
        get { value! }
        set { value = newValue }
    }
}
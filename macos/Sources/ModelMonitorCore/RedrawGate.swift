/// Lets one redraw wait at a time.
///
/// The menu bar reports a status item's appearance far more often than the appearance
/// changes: about 2,400 times a second while a menu bar manager was moving the new
/// item into its place. Redrawing for each report kept a processor core busy for as
/// long as that went on.
public struct RedrawGate {
    private var waiting = false

    public init() {}

    /// A redraw is wanted. False when one is already waiting.
    public mutating func request() -> Bool {
        if waiting { return false }
        waiting = true
        return true
    }

    /// The redraw that was waiting starts now.
    public mutating func began() {
        waiting = false
    }
}

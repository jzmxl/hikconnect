/// How long nothing has been heard, in seconds.
///
/// Now and then iOS holds up a whole app for a while. Whatever arrived meanwhile hasn't
/// been read yet, which mustn't be mistaken for silence, so time like that isn't counted.
struct Silence {
    private var heardAt: Double, lookedAt: Double

    init(since now: Double) { (heardAt, lookedAt) = (now, now) }

    mutating func heard(at now: Double) { heardAt = now }

    /// To be asked regularly. Being asked late shows that the app was held up.
    mutating func length(at now: Double, every interval: Double) -> Double {
        let late = now - lookedAt - interval
        lookedAt = now
        // After longer than this it was put away, and nobody is likely to be there still.
        if late > 1, late < 60 { heardAt = min(now, heardAt + late) }
        return now - heardAt
    }
}

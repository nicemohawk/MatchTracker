/// What became of a match that has ended, for the watch's summary to say.
public enum MatchSaveResult: Equatable, Sendable {
    case saved
    /// Nothing could be written, but the file it was played in is still there for a later launch to save.
    case savedLater
    case lost

    public init(isRecordSaved: Bool, isFileLeft: Bool) {
        self = isRecordSaved ? .saved : isFileLeft ? .savedLater : .lost
    }
}

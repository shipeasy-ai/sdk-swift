/// SDK version, single source for the `sdk_version` wire field. Bumped in lockstep
/// with the `VERSION` file (SwiftPM publishes by git tag, so no compile-time read
/// of `VERSION` exists — this constant IS the source the event reports).
public let SDK_VERSION = "3.4.0"

# SwiftTerm in MacTern

The macOS target is based on [SwiftTerm 1.20.0](https://github.com/migueldeicaza/SwiftTerm/tree/5d14406844143538cd8f8851d2d8a67c1fe443e5), used under the accompanying MIT license. This package contains the library sources used by MacTern.

MacTern adds controls for optional ligatures and text antialiasing in its Core Graphics renderer. The glyph-to-cell mapping follows [SwiftTerm #712](https://github.com/migueldeicaza/SwiftTerm/pull/712) so that shaping preserves terminal positions, backgrounds, and decorations. `SwiftTermBuildInfo` records the upstream version without a build plugin or a network dependency.

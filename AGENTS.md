# MacTern builds

Use the shared Xcode scheme and its default DerivedData location for development builds and UI verification.

```sh
xcodebuild -project MacTern.xcodeproj -scheme MacTern -configuration Debug -destination 'platform=macOS' build
```

Run the resulting `MacTern.app` in place from Xcode's `Build/Products/Debug` directory. Reuse that product path and the `com.mactern.MacTern` bundle identifier for every UI verification run. Renamed or re-identified copies create extra entries in macOS Local Network privacy settings.

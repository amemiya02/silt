set shell := ["zsh", "-cu"]

derived_data := "build/DerivedData"
app_bundle := derived_data + "/Build/Products/Debug/Silt.app"
release_app_bundle := derived_data + "/Build/Products/Release/Silt.app"

default:
    @just --list

# Install XcodeGen via Homebrew if needed and resolve SwiftPM packages
setup:
    @command -v xcodegen >/dev/null 2>&1 || brew install xcodegen
    swift package resolve

# Build SiltCore and silt CLI (Debug)
build:
    swift build

# Run the entire SiltCore APFS integration and unit test suite
test:
    swift test

# Build release silt CLI binary
build-cli:
    swift build -c release --product silt

# Alias for build-cli
cli: build-cli

# Generate App/Silt.xcodeproj from App/project.yml (never commit .xcodeproj)
generate-app:
    cd App && xcodegen generate

# Build native Silt.app with Ad-Hoc local signing (no Apple Developer account required)
build-app: generate-app
    xcodebuild \
        -project App/Silt.xcodeproj \
        -scheme Silt \
        -configuration Debug \
        -derivedDataPath {{derived_data}} \
        -packageAuthorizationProvider netrc \
        build

# Alias for build-app
app: build-app

# Build unsigned Silt.app (matching GitHub Actions PR verification)
build-app-unsigned: generate-app
    xcodebuild \
        -project App/Silt.xcodeproj \
        -scheme Silt \
        -configuration Debug \
        -derivedDataPath {{derived_data}} \
        -packageAuthorizationProvider netrc \
        CODE_SIGNING_ALLOWED=NO \
        build

# Validate bundled YAML rules and audit source code for stubs or lint issues
lint: build
    "$(swift build --show-bin-path)/silt" rules validate Rules
    @! grep -rnE "TODO|FIXME|fatalError\(\"Not implemented" Sources App/Sources
    @if command -v swiftlint >/dev/null 2>&1; then swiftlint lint --quiet; else echo "swiftlint not installed (skipping optional lint)"; fi

# Build release Silt.app and create a compressed macOS DMG installer
package-dmg version="0.1.0": generate-app
    xcodebuild \
        -project App/Silt.xcodeproj \
        -scheme Silt \
        -configuration Release \
        -derivedDataPath {{derived_data}} \
        -packageAuthorizationProvider netrc \
        build
    rm -rf build/dmg-stage "build/Silt-{{version}}.dmg"
    mkdir -p build/dmg-stage
    cp -R "{{release_app_bundle}}" build/dmg-stage/Silt.app
    ln -s /Applications build/dmg-stage/Applications
    hdiutil create \
        -volname "Silt {{version}}" \
        -srcfolder build/dmg-stage \
        -ov \
        -format UDZO \
        "build/Silt-{{version}}.dmg"
    rm -rf build/dmg-stage
    @echo "Created build/Silt-{{version}}.dmg"

# Alias for package-dmg
dmg version="0.1.0": (package-dmg version)

# Remove build outputs and generated Xcode project
clean:
    swift package clean
    rm -rf App/Silt.xcodeproj build

# Re-render the app icon (docs/assets/icon.png + AppIcon.appiconset) from scripts/render-icon.swift
icon:
    scripts/make-appiconset.sh

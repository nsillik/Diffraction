// swift-tools-version: 6.0
import PackageDescription

#if TUIST
  import ProjectDescription

  // External products default to static frameworks, so each executable gets one copy of each library.
  let packageSettings = PackageSettings(productTypes: [:])
#endif

let package = Package(
  name: "DiffractionDependencies",
  dependencies: [
    .package(url: "https://github.com/pointfreeco/swift-dependencies", exact: "1.17.2"),
    // Tree-sitter core and grammars, vendored as C (see docs/tech-stack.md, "Syntax highlighting").
    .package(path: "../Packages/Grammars"),
  ]
)

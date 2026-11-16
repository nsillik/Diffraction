// swift-tools-version: 6.0
import PackageDescription

#if TUIST
  import ProjectDescription

  // External products default to static frameworks, so each executable gets one copy of each library.
  let packageSettings = PackageSettings(
    productTypes: [:],
    targetSettings: [
      // Test support links the Testing framework, which needs macOS 14. The package declares macOS 10.15,
      // so the linker warns. Tests run on the app's own minimum, macOS 26.
      "IssueReportingTestSupport": .settings(base: ["MACOSX_DEPLOYMENT_TARGET": "26.0"])
    ]
  )
#endif

let package = Package(
  name: "DiffractionDependencies",
  dependencies: [
    .package(url: "https://github.com/pointfreeco/swift-dependencies", exact: "1.17.2"),
    // The review store's database (see docs/tech-stack.md, "Cross-process changes").
    .package(url: "https://github.com/pointfreeco/sqlite-data", exact: "1.13.0"),
    // Parses comments and replies as Markdown (see docs/agentic-features.md, "Comments").
    .package(url: "https://github.com/swiftlang/swift-markdown", exact: "0.9.0"),
    // Tree-sitter core and grammars, vendored as C (see docs/tech-stack.md, "Syntax highlighting").
    .package(path: "../Packages/Grammars"),
  ]
)

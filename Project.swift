import ProjectDescription

let version = "0.1.0"
/// Only a fallback: each build of the app stamps its own number (see README.md, "Build numbers").
let build = "1"
let macOS: DeploymentTargets = .macOS("26.0")

/// Settings for first-party targets only. External packages keep their own, because Tuist adds
/// `-suppress-warnings` to them and Tree-sitter's C grammars produce warnings.
let firstParty: SettingsDictionary = [
  "SWIFT_VERSION": "6.0",
  "SWIFT_STRICT_CONCURRENCY": "complete",
  "SWIFT_APPROACHABLE_CONCURRENCY": "YES",
  "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
  "GCC_TREAT_WARNINGS_AS_ERRORS": "YES",
  "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
  "MARKETING_VERSION": .string(version),
  "CURRENT_PROJECT_VERSION": .string(build),
]

/// UI modules default to the main actor. Git, ReviewStore, and the CLI stay nonisolated.
let mainActorByDefault: SettingsDictionary = ["SWIFT_DEFAULT_ACTOR_ISOLATION": "MainActor"]

func framework(
  _ name: String,
  dependencies: [TargetDependency],
  resources: ResourceFileElements? = nil,
  settings: SettingsDictionary = [:]
) -> Target {
  .target(
    name: name,
    destinations: .macOS,
    product: .staticFramework,
    bundleId: "dev.diffraction.\(name)",
    deploymentTargets: macOS,
    sources: ["Sources/\(name)/**"],
    resources: resources,
    dependencies: dependencies,
    settings: .settings(base: settings)
  )
}

func tests(_ name: String, testing target: String, dependencies: [TargetDependency] = []) -> Target {
  .target(
    name: "\(name)Tests",
    destinations: .macOS,
    product: .unitTests,
    bundleId: "dev.diffraction.\(name)Tests",
    deploymentTargets: macOS,
    sources: ["ReviewStore", "AgentInterface"].contains(name)
      ? ["Tests/\(name)Tests/**", "Tests/Support/TemporaryStore.swift"]
      : ["Tests/\(name)Tests/**"],
    dependencies: [.target(name: target)] + dependencies
  )
}

let project = Project(
  name: "Diffraction",
  options: .options(
    automaticSchemesOptions: .disabled,
    developmentRegion: "en"
  ),
  settings: .settings(base: firstParty),
  targets: [
    framework("Git", dependencies: [.external(name: "Dependencies")]),
    framework(
      "ReviewStore",
      dependencies: [
        .target(name: "Git"), .external(name: "Dependencies"), .external(name: "SQLiteData"), .external(name: "GRDB"),
      ]
    ),
    // Highlighting stays nonisolated, because it runs on worker threads. The CLI never links it.
    framework(
      "Highlighting",
      dependencies: [
        .target(name: "Git"),
        .external(name: "Dependencies"),
        // C only, from the local Grammars package (see docs/tech-stack.md, "Syntax highlighting").
        .external(name: "CTreeSitter"),
        .external(name: "Grammars"),
      ],
      resources: [.folderReference(path: "Sources/Highlighting/Queries")]
    ),
    framework(
      "DiffViewer",
      dependencies: [.target(name: "Git"), .target(name: "Highlighting"), .external(name: "Dependencies")],
      settings: mainActorByDefault
    ),
    // The MCP server and the CLI's review commands. Nonisolated, linked only by the CLI.
    framework("AgentInterface", dependencies: [.target(name: "Git"), .target(name: "ReviewStore")]),
    // Comment threads, the composer, and Markdown, shared by the inline threads and the inspector.
    framework(
      "ReviewUI",
      dependencies: [
        .target(name: "Git"), .target(name: "ReviewStore"), .external(name: "Dependencies"),
        .external(name: "Markdown"),
      ],
      settings: mainActorByDefault
    ),
    .target(
      // The target name must differ from the app's by more than case, because build paths collide on
      // a case-insensitive disk. PRODUCT_NAME makes the binary `diffraction`.
      name: "DiffractionCLI",
      destinations: .macOS,
      product: .commandLineTool,
      bundleId: "dev.diffraction.cli",
      deploymentTargets: macOS,
      infoPlist: .extendingDefault(with: [:]),
      sources: ["Sources/CLI/**"],
      dependencies: [
        .target(name: "Git"),
        .target(name: "ReviewStore"),
        .target(name: "AgentInterface"),
        .external(name: "Dependencies"),
      ],
      settings: .settings(base: [
        "PRODUCT_NAME": "diffraction",
        "PRODUCT_MODULE_NAME": "DiffractionCLI",
        "CREATE_INFOPLIST_SECTION_IN_BINARY": "YES",
      ])
    ),
    .target(
      name: "Diffraction",
      destinations: .macOS,
      product: .app,
      bundleId: "dev.diffraction.Diffraction",
      deploymentTargets: macOS,
      // A complete plist: Tuist's default adds NSMainStoryboardFile, which a SwiftUI app does not have.
      infoPlist: .dictionary([
        "CFBundleDevelopmentRegion": "$(DEVELOPMENT_LANGUAGE)",
        "CFBundleExecutable": "$(EXECUTABLE_NAME)",
        "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "$(PRODUCT_NAME)",
        "CFBundleDisplayName": "Diffraction",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "$(MARKETING_VERSION)",
        "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
        "LSMinimumSystemVersion": "$(MACOSX_DEPLOYMENT_TARGET)",
        "LSApplicationCategoryType": "public.app-category.developer-tools",
        "NSPrincipalClass": "NSApplication",
        "NSHumanReadableCopyright": "Copyright © 2026 Diffraction contributors. GPL-3.0-or-later.",
        "CFBundleURLTypes": [
          [
            "CFBundleURLName": "dev.diffraction.Diffraction",
            "CFBundleURLSchemes": ["diffraction"],
          ]
        ],
      ]),
      sources: ["Sources/App/**"],
      resources: [
        "Resources/AppIcon.icon",
        "LICENSE",
        "Resources/SwiftPackageNotices.txt",
        "Packages/Grammars/Acknowledgements.md",
      ],
      copyFiles: [
        // The CLI ships inside the app at Contents/Helpers/diffraction (see docs/tech-stack.md, "CLI install").
        .wrapper(
          name: "Embed Command Line Tool",
          subpath: "Contents/Helpers",
          files: [.buildProduct(name: "DiffractionCLI", codeSignOnCopy: true)]
        )
      ],
      scripts: [
        // Runs on every build, after Info.plist is processed and before signing.
        .post(
          script: #"/usr/bin/python3 -I "$SRCROOT/scripts/stamp-build-number.py" "$TARGET_BUILD_DIR/$INFOPLIST_PATH" "$SRCROOT""#,
          name: "Stamp Build Number",
          inputPaths: ["$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)"],
          basedOnDependencyAnalysis: false
        )
      ],
      dependencies: [
        .target(name: "Git"),
        .target(name: "ReviewStore"),
        .target(name: "DiffViewer"),
        .target(name: "ReviewUI"),
        // Build order only: the CLI is copied into the bundle, not linked.
        .target(name: "DiffractionCLI"),
        .external(name: "Dependencies"),
      ],
      settings: .settings(base: mainActorByDefault.merging([
        "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
        // Keep using the system accent color when compiling the icon.
        "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "",
        // The sandbox allows writes only to the exact files a phase declares, and the build counter's file
        // name changes each day.
        "ENABLE_USER_SCRIPT_SANDBOXING": "NO",
      ]))
    ),
    tests("Git", testing: "Git"),
    tests("ReviewStore", testing: "ReviewStore", dependencies: [.external(name: "DependenciesTestSupport")]),
    tests("Highlighting", testing: "Highlighting"),
    tests("DiffViewer", testing: "DiffViewer"),
    tests("ReviewUI", testing: "ReviewUI"),
    tests("AgentInterface", testing: "AgentInterface", dependencies: [.external(name: "DependenciesTestSupport")]),
    // Hosted by the app, which skips its bare-launch open panel under tests.
    .target(
      name: "DiffractionTests",
      destinations: .macOS,
      product: .unitTests,
      bundleId: "dev.diffraction.DiffractionTests",
      deploymentTargets: macOS,
      sources: ["Tests/DiffractionTests/**", "Tests/Support/TemporaryStore.swift"],
      dependencies: [.target(name: "Diffraction")],
      settings: .settings(base: mainActorByDefault)
    ),
  ],
  schemes: [
    .scheme(
      name: "Diffraction",
      buildAction: .buildAction(targets: ["Diffraction", "DiffractionCLI"]),
      testAction: .targets(["GitTests", "ReviewStoreTests", "HighlightingTests", "DiffViewerTests", "ReviewUITests", "AgentInterfaceTests", "DiffractionTests"]),
      runAction: .runAction(executable: "Diffraction")
    ),
    .scheme(
      name: "diffraction-cli",
      buildAction: .buildAction(targets: ["DiffractionCLI"]),
      runAction: .runAction(executable: "DiffractionCLI", arguments: .arguments(launchArguments: [.launchArgument(name: "--help", isEnabled: true)]))
    ),
  ]
)

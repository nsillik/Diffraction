// swift-tools-version: 6.0
// A placeholder until the vendoring script generates this package (see docs/tech-stack.md, "Syntax highlighting").
// It keeps the products the app links, so the script can replace this file without changing Project.swift.
import PackageDescription

let package = Package(
  name: "Grammars",
  platforms: [.macOS("26.0")],
  products: [
    .library(name: "CTreeSitter", targets: ["CTreeSitter"]),
    .library(name: "Grammars", targets: ["Grammars"]),
  ],
  targets: [
    .target(name: "CTreeSitter", path: "Sources/CTreeSitter", publicHeadersPath: "include"),
    .target(name: "Grammars", path: "Sources/Grammars", publicHeadersPath: "include"),
  ]
)

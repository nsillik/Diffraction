import DiffViewer
import Git
import ReviewStore
import SwiftUI

struct SettingsView: View {
  @State private var model = SettingsModel()

  var body: some View {
    TabView {
      Tab("General", systemImage: "gearshape") {
        GeneralSettingsView()
      }
      Tab("Tools", systemImage: "hammer") {
        ToolsSettingsView(model: model)
      }
      Tab("Command Line", systemImage: "terminal") {
        CommandLineSettingsView(model: model)
      }
      Tab("Agents", systemImage: "paperplane") {
        AgentSettingsView()
      }
    }
    .frame(width: 560)
    .task { await model.task() }
  }
}

struct ToolsSettingsView: View {
  let model: SettingsModel

  var body: some View {
    Form {
      Section {
        ForEach(Tool.allCases, id: \.self) { tool in
          ToolRow(tool: tool, model: model)
        }
      } footer: {
        VStack(alignment: .leading, spacing: 8) {
          Text(pathSourceDescription)
            .font(.caption)
            .foregroundStyle(.secondary)
          HStack {
            Spacer()
            Button("Look Up Again") {
              Task { await model.lookUpAgainButtonTapped() }
            }
          }
        }
      }
    }
    .formStyle(.grouped)
  }

  private var pathSourceDescription: String {
    switch model.environment?.pathSource {
    case nil: "Looking up tools…"
    case let .loginShell(shell): "Searched the PATH from your login shell (\(shell)), then common install locations."
    case .processEnvironment: "Searched this process's PATH, then common install locations."
    case let .fallback(reason): "Your login shell's PATH could not be read (\(reason)). Searched common install locations."
    }
  }
}

struct ToolRow: View {
  let tool: Tool
  let model: SettingsModel

  var body: some View {
    LabeledContent {
      VStack(alignment: .trailing, spacing: 4) {
        status
        TextField(
          "Path override",
          text: Binding(
            get: { model.overrides[tool] ?? "" },
            set: { model.overrideChanged(tool, to: $0) }
          ),
          prompt: Text("Automatic")
        )
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: 280)
      }
    } label: {
      Text(tool.displayName)
        .font(.body.monospaced())
    }
  }

  @ViewBuilder
  private var status: some View {
    switch model.environment?.tools[tool] {
    case nil:
      ProgressView().controlSize(.small)
    case let .success(resolved):
      Text(resolved.path)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
    case let .failure(error):
      Label(error.errorDescription ?? "Not found", systemImage: "exclamationmark.triangle")
        .font(.caption)
        .foregroundStyle(.red)
    }
  }
}

struct CommandLineSettingsView: View {
  let model: SettingsModel

  var body: some View {
    Form {
      Section {
        LabeledContent("Status") {
          Text(statusDescription)
            .foregroundStyle(.secondary)
        }
        LabeledContent("Link") {
          Text(model.installer.link.path)
            .font(.caption.monospaced())
            .textSelection(.enabled)
        }
      } footer: {
        VStack(alignment: .leading, spacing: 8) {
          if let message = model.installMessage {
            Text(message)
              .font(.caption)
              .textSelection(.enabled)
          }
          HStack {
            Spacer()
            Button("Install Command Line Tool") {
              Task { await model.installCommandLineToolButtonTapped() }
            }
          }
        }
      }
    }
    .formStyle(.grouped)
  }

  private var statusDescription: String {
    switch model.commandLineToolStatus {
    case .notInstalled: "Not installed"
    case .installed: "Installed"
    case let .linkedElsewhere(path): "Linked to another copy at \(path)"
    case .blocked: "A file that is not a link is in the way"
    }
  }
}

/// How the window shows the diff.
struct GeneralSettingsView: View {
  @AppStorage(SidebarView.fullTreeKey) private var showsFullTree = false
  @AppStorage(DiffFont.familyKey) private var fontFamily = ""
  @AppStorage(DiffFont.sizeKey) private var fontSize = Double(DiffFont.defaultSize)
  @AppStorage(LineWrapping.key) private var wrapsLines = false
  @State private var families: [String] = []

  private var font: DiffFont { DiffFont(family: fontFamily, size: CGFloat(fontSize)) }

  var body: some View {
    Form {
      Section {
        Picker("Font", selection: $fontFamily) {
          Text("System Monospaced").tag("")
          if !fontFamily.isEmpty, !families.contains(fontFamily) {
            Text(families.isEmpty ? fontFamily : "\(fontFamily) (not installed)").tag(fontFamily)
          }
          if !families.isEmpty { Divider() }
          ForEach(families, id: \.self) { family in
            Text(family).tag(family)
          }
        }
        Picker(
          "Size",
          selection: Binding(get: { Double(font.size) }, set: { fontSize = $0 })
        ) {
          ForEach(DiffFont.sizes, id: \.self) { size in
            Text("\(Int(size)) pt").tag(Double(size))
          }
        }
        LabeledContent("Preview") {
          Text(verbatim: "if total >= 0 { return \"0O 1lI\" }")
            .font(Font(font.nsFont))
            .lineLimit(1)
            .textSelection(.enabled)
        }
      } header: {
        Text("Diff")
      } footer: {
        Text(
          "Only fixed-pitch fonts are listed. Comment threads follow the size, and the sidebar and toolbar follow the system's. View › Bigger (⌘+), Smaller (⌘−), and Actual Size (⌘0) change the size too."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Section {
        Toggle("Wrap long lines", isOn: $wrapsLines)
      } footer: {
        Text(
          "Long lines wrap to the width of their side, and continue after their indent. Off, they scroll sideways. View › Wrap Lines (⌥⌘L) changes it too."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Section {
        Toggle("Show folders as a full tree", isOn: $showsFullTree)
      } footer: {
        Text(
          "The sidebar groups files by folder, one group per folder. With this on, it shows every folder level as a tree you can expand and collapse."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
    .task { families = await DiffFont.fixedPitchFamilies() }
  }
}

/// How Send to Agent reaches agent sessions (see docs/agentic-features.md, "Live push").
struct AgentSettingsView: View {
  @AppStorage(SettingsModel.allowsUntestedAgentVersionsKey) private var allowsUntestedVersions = false

  var body: some View {
    Form {
      Section {
        Toggle("Push to untested agent versions", isOn: $allowsUntestedVersions)
      } footer: {
        Text(Self.footer)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }

  /// What the setting covers, with each agent's tested versions.
  static var footer: String {
    let tested = AgentKind.allCases.map { "\($0.displayName) \($0.testedVersionsDescription)" }
    return "Send to Agent writes the review's prompt into the agent's session. Diffraction has tested this with \(tested.joined(separator: " and ")). With other versions it copies the prompt instead, unless this is on."
  }
}

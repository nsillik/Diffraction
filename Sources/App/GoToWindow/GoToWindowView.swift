import SwiftUI

/// Go to Window's list. The panel's search field keeps the keys.
struct GoToWindowList: View {
  let model: GoToWindowModel
  let selectionChanged: () -> Void

  static let rowHeight: CGFloat = 46
  static let padding: CGFloat = 8

  /// Where the selected row is. The same window can move among the rows as the query changes.
  private struct Position: Equatable {
    var query: String
    var id: ObjectIdentifier?
    var index: Int?
  }

  var body: some View {
    let rows = model.rows
    let selectedID = model.selectedID
    let position = Position(query: model.query, id: selectedID, index: rows.firstIndex { $0.id == selectedID })
    ScrollViewReader { proxy in
      ScrollView {
        VStack(spacing: 0) {
          ForEach(rows) { row in
            Button {
              model.rowClicked(row.id)
            } label: {
              GoToWindowRow(row: row, isSelected: row.id == selectedID)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row.entry.accessibilityLabel)
            .accessibilityAddTraits(row.id == selectedID ? .isSelected : [])
          }
        }
        .padding(Self.padding)
      }
      // A row cut at the bottom says there are more, and an always-shown scroller would draw its track here.
      .scrollIndicators(.never)
      .onChange(of: position) {
        if let selectedID { proxy.scrollTo(selectedID) }
      }
      .onChange(of: selectedID) {
        selectionChanged()
      }
    }
    .overlay {
      if rows.isEmpty {
        Text(model.query.isEmpty ? "No open windows" : "No matching windows")
          .foregroundStyle(.secondary)
      }
    }
  }
}

struct GoToWindowRow: View {
  let row: GoToWindowModel.Row
  let isSelected: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 6) {
        text(.folder)
          .layoutPriority(1)
        text(.repository)
          .foregroundStyle(secondary)
        Spacer(minLength: 12)
        if let state = row.entry.state {
          HStack(spacing: 4) {
            Image(systemName: state.symbol)
            text(.state)
          }
          .font(.callout)
          .foregroundStyle(secondary)
          .layoutPriority(2)
        }
      }
      HStack(spacing: 6) {
        if row.entry.branch != nil {
          Image(systemName: "arrow.triangle.branch")
          text(.branch)
            .layoutPriority(1)
          Text("\u{00B7}")
        }
        text(.comparison)
        Spacer(minLength: 12)
        if row.entry.session != nil {
          Image(systemName: "terminal")
          text(.session)
        }
      }
      .font(.callout)
      .foregroundStyle(secondary)
    }
    .lineLimit(1)
    .truncationMode(.middle)
    .foregroundStyle(isSelected ? Color(nsColor: .alternateSelectedControlTextColor) : .primary)
    .padding(.horizontal, 10)
    .frame(maxWidth: .infinity, minHeight: GoToWindowList.rowHeight, maxHeight: GoToWindowList.rowHeight)
    .background {
      if isSelected {
        RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .selectedContentBackgroundColor))
      }
    }
    .contentShape(Rectangle())
  }

  private var secondary: Color {
    isSelected ? Color(nsColor: .alternateSelectedControlTextColor).opacity(0.85) : .secondary
  }

  /// A part with its matched characters bold and underlined.
  @ViewBuilder private func text(_ part: WindowEntry.Part) -> some View {
    if let string = row.entry[part] {
      Text(Self.highlighted(string, offsets: row.matches[part] ?? []))
    }
  }

  static func highlighted(_ string: String, offsets: Set<Int>) -> AttributedString {
    var text = AttributedString()
    for (offset, character) in string.enumerated() {
      var piece = AttributedString(String(character))
      if offsets.contains(offset) {
        piece.inlinePresentationIntent = .stronglyEmphasized
        piece.underlineStyle = .single
      }
      text += piece
    }
    return text
  }
}

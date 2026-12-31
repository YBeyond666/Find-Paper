import SwiftUI

/// The field editor scrolls horizontally. The surrounding form owns the
/// clear control, focus ring and submit action.
struct SearchInput: View {
    let prompt: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        TextField(prompt, text: Binding(
            get: { text },
            set: { text = SearchText.singleLine($0) }
        ), axis: .horizontal)
        .textFieldStyle(.plain)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(minWidth: 0, maxWidth: .infinity)
    }
}

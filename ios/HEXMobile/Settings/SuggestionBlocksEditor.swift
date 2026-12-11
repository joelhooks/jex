import SwiftUI

/// Settings › Labs › Don't suggest words: the words you chose Don't suggest for in the keyboard's
/// strip, each with a button that takes it back (`SuggestionBlockSettings`).
struct SuggestionBlocksEditor: View {
    private let settings = SuggestionBlockSettings()

    @State private var words: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(words, id: \.self) { word in
                HStack(spacing: 10) {
                    Text(word)
                        .font(.callout)
                        .foregroundStyle(HexTheme.textBase)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button {
                        remove(word)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(HexTheme.textMuted)
                            .frame(width: 26, height: 26)
                            .background(HexTheme.layer02, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Suggest \(word) again")
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .frame(minHeight: 36)
                .background(
                    HexTheme.layer01,
                    in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous)
                )
            }

            Text(words.isEmpty
                ? String(localized: "Hold a suggested word in the keyboard, then tap Don't suggest")
                : String(localized: "Tap × to have a word suggested again"))
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("suggestion-blocks")
        .onAppear { words = settings.words }
    }

    private func remove(_ word: String) {
        settings.unblock(word)
        words = settings.words
    }
}

import SwiftUI

/// The bar: gutter at 18 pt, text at 52 pt, answer and copy on the right edge.
struct BarView: View {
    @Bindable var model: BarModel
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.forward")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.ink3)
                .frame(width: 22, height: 28)

            TextField("Type math", text: $model.input)
                .textFieldStyle(.plain)
                .font(.system(size: 22))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .focused($focused)
                .onExitCommand { model.escape(close: close) }

            if !model.answer.isEmpty {
                HStack(spacing: 0) {
                    Text(model.approximate ? "≈" : "=")
                        .font(Theme.math(24))
                        .foregroundStyle(Theme.fnc)
                        .padding(.horizontal, 7)
                    Text(model.answer)
                        .font(Theme.math(30))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                }
                copyButton
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 18)
        .frame(width: BarController.width)
        .background {
            ZStack {
                Rectangle().fill(.regularMaterial)
                Theme.paper
            }
            .clipShape(.rect(cornerRadius: 24))
        }
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(Theme.edge, lineWidth: 0.5))
        .onChange(of: model.input, initial: true) { model.evaluate() }
        .onChange(of: model.focusRequest, initial: true) { focused = true }
    }

    private var copyButton: some View {
        Button { model.copyAnswer() } label: {
            HStack(spacing: 6) {
                Image(systemName: model.copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
                Text("⌘C").font(.system(size: 11))
            }
            .frame(minWidth: 28, minHeight: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.ink3)
        .help("Copy answer (⌘C)")
        .accessibilityLabel(model.copied ? "Copied" : "Copy answer")
    }
}

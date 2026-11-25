import SwiftUI

/// The bar: gutter at 18 pt, text at 52 pt, answer and copy on the right edge, the forms line under them.
struct BarView: View {
    @Bindable var model: BarModel
    let close: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            inputRow
            if !model.forms.isEmpty { formsLine }
        }
        .frame(width: BarController.width)
        .background { paper }
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(Theme.edge, lineWidth: 0.5))
        .onChange(of: model.input, initial: true) { model.evaluate() }
        .task { focused = true }   // runs on every show: the controller installs a fresh view each time
    }

    private var inputRow: some View {
        HStack(spacing: 12) {
            Glyph.prompt
                .stroke(Theme.ink3, style: Glyph.stroke(1.8))
                .frame(width: 22, height: 22)
                .frame(width: 22, height: 28)
            TextField("", text: $model.input, prompt: Text("Type math").font(.system(size: 22)).foregroundStyle(Theme.ink3))
                .textFieldStyle(.plain)
                .font(Theme.math(22))      // what you type is in the math face; only the placeholder is UI text
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .focused($focused)
                .onExitCommand { model.escape(close: close) }
            if !model.answer.isEmpty {
                HStack(spacing: 0) {
                    Text(model.approximate ? "≈" : "=")
                        .font(Theme.math(24))
                        .foregroundStyle(Theme.fnc)
                        .padding(.horizontal, 24 * 0.2778)   // --mu-rel
                    Group {
                        if let tree = model.tree { MathView(node: tree, size: 30) }
                        else if model.shownForm.isCode { Text(model.answer).font(Theme.mono(22)) }
                        else { Text(model.answer).font(Theme.math(30)) }
                    }
                    .foregroundStyle(Theme.ink)
                }
                .fixedSize()   // the answer never gives way to the text field: = included
                copyButton
            }
        }
        .frame(minHeight: 46)
        .padding(.vertical, 14)
        .padding(.horizontal, 18)
    }

    /// The Settings segmented control and "⇥ next", pulled left so the first label sits on the text line; a note on the right.
    private var formsLine: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                ForEach(model.forms, id: \.self) { form in
                    let on = form == model.shownForm
                    Button(form.title) { model.select(form) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: on ? .medium : .regular))
                        .foregroundStyle(on ? Theme.ink : Theme.ink3)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 10)
                        .background {
                            if on { RoundedRectangle(cornerRadius: 6).fill(Theme.seg).shadow(color: Theme.segShadow, radius: 1, y: 1) }
                        }
                        .contentShape(.rect)
                        .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(2)
            .background(Theme.wash, in: .rect(cornerRadius: 8))
            .padding(.leading, -12)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Answer form")
            Text("⇥ next").font(.system(size: 11)).foregroundStyle(Theme.ink3)
            Spacer(minLength: 0)
            if let note = model.note { Text(note).font(.system(size: 11)).foregroundStyle(Theme.ink3) }
        }
        .frame(minHeight: 28)
        .padding(.leading, 52)
        .padding(.trailing, 18)
        .padding(.bottom, 14)
    }

    /// Washi: paper over a blur, grain behind the content. Reduce Transparency makes it solid; Increase Contrast drops the grain.
    private var paper: some View {
        ZStack {
            if reduceTransparency {
                Theme.paperSolid
            } else {
                Rectangle().fill(.regularMaterial)
                Theme.paper
            }
            if contrast != .increased {
                Paper.grain.renderingMode(.template).resizable(resizingMode: .tile)
                    .foregroundStyle(Theme.grainInk).opacity(0.3)
            }
        }
        .clipShape(.rect(cornerRadius: 24))
    }

    /// The one copy button: just the icon; ⌘C lives in its tooltip. Copied: the icon snaps into a check.
    private var copyButton: some View {
        Button { model.copyAnswer() } label: {
            ZStack {
                if model.copied {
                    Glyph.check.stroke(Theme.ink2, style: Glyph.stroke(2.2))
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                } else {
                    Glyph.copy.stroke(Theme.ink2, style: Glyph.stroke(1.8))
                        .transition(.opacity)
                }
            }
            .frame(width: 16, height: 16)
            .animation(.easeOut(duration: reduceMotion ? 0.1 : 0.12), value: model.copied)
            .frame(width: 28, height: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.trailing, -6)   // pulled right by its inset so the icon's edge meets the right line
        .help("Copy (⌘C)")
        .accessibilityLabel(model.copied ? "Copied" : "Copy answer")
        .accessibilityHint("Command C")
    }
}

/// Sangi's own glyphs, drawn on the design's 24-point grid.
enum Glyph {
    static func stroke(_ width: CGFloat) -> StrokeStyle { StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round) }

    static let prompt = Grid24 { p in
        p.move(to: CGPoint(x: 7, y: 7)); p.addLine(to: CGPoint(x: 12, y: 12)); p.addLine(to: CGPoint(x: 7, y: 17))
        p.move(to: CGPoint(x: 13, y: 17)); p.addLine(to: CGPoint(x: 17, y: 17))
    }
    static let copy = Grid24 { p in
        p.addRoundedRect(in: CGRect(x: 8, y: 8, width: 12, height: 12), cornerSize: CGSize(width: 2.5, height: 2.5))
        p.move(to: CGPoint(x: 16, y: 8)); p.addLine(to: CGPoint(x: 16, y: 6))
        p.addQuadCurve(to: CGPoint(x: 14, y: 4), control: CGPoint(x: 16, y: 4)); p.addLine(to: CGPoint(x: 6, y: 4))
        p.addQuadCurve(to: CGPoint(x: 4, y: 6), control: CGPoint(x: 4, y: 4)); p.addLine(to: CGPoint(x: 4, y: 14))
        p.addQuadCurve(to: CGPoint(x: 6, y: 16), control: CGPoint(x: 4, y: 16)); p.addLine(to: CGPoint(x: 8, y: 16))
    }
    static let check = Grid24 { p in
        p.move(to: CGPoint(x: 5, y: 12.5)); p.addLine(to: CGPoint(x: 9.5, y: 17)); p.addLine(to: CGPoint(x: 19, y: 7.5))
    }

    /// A path drawn in a 24 × 24 box, scaled to whatever frame it is given.
    struct Grid24: Shape {
        let draw: @Sendable (inout Path) -> Void
        init(_ draw: @escaping @Sendable (inout Path) -> Void) { self.draw = draw }
        func path(in rect: CGRect) -> Path {
            var p = Path()
            draw(&p)
            return p.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24).translatedBy(x: rect.minX, y: rect.minY))
        }
    }
}

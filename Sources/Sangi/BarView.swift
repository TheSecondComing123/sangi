import SwiftUI

/// The bar: gutter at 18 pt, text at 52 pt, answer and copy on the right edge; the status and forms lines under them.
struct BarView: View {
    @Bindable var model: BarModel
    @FocusState private var focus: BarFocus?
    @Namespace private var formThumb
    @State private var answerSize = CGSize.zero
    @State private var fieldWidth: CGFloat = 0
    @State private var previewFits = false
    @State private var connectorMeasure: ConnectorMeasure?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private static let editorMetrics = NSLayoutManager()

    var body: some View {
        let hint = model.isSearchingHelp ? nil : model.argumentHint
        let shown = model.shown
        let measurementSize = inputSize
        let connector = usesConnectorLayout(shown)
        let inlineAnswerWidth = max(0, 380 - (BarController.width - model.barWidth))
        let measureConnector = connector && model.isAppending && !model.isComposing &&
            model.input == shown.input && model.ghost.isEmpty && !shown.answer.isEmpty &&
            answerSize.width <= inlineAnswerWidth && answerSize.height <= longHeight &&
            answerNeedsSeparateRow(shown, connector: true, useMeasured: false)
        let isLong = shown.summary == nil &&
            (answerSize.width > inlineAnswerWidth || answerSize.height > longHeight || answerNeedsSeparateRow(shown, connector: connector))
        CardHeight {
            VStack(alignment: .leading, spacing: 0) {
                inputRow(shown, isLong: isLong, connector: connector)
                if model.helpPage == .library {
                    HelpLibraryView(rows: model.helpRows, selected: model.selectedHelpEntry?.id,
                                    examples: model.helpLibraryExamples,
                                    scale: scale, visibleScreenHeight: helpScreenHeight,
                                    caretIsXOR: model.math.caretIsXOR, useTemplate: model.useHelpExample)
                        .e2eView("help-library")
                } else if model.helpPage == .basics {
                    HelpView(scale: scale, visibleScreenHeight: helpScreenHeight,
                             width: model.barWidth, caretIsXOR: model.math.caretIsXOR, examples: model.helpExamples,
                             useExample: model.useHelpExample)
                        .e2eView("help")
                } else {
                    if shown.showsResult {
                        if let curves = shown.plot {
                            MathView.Plot(curves: curves, scale: scale)
                            if let note = shown.plotNote { statusLine(.warning(AttributedString(note))) }
                        } else if isLong && !shown.answer.isEmpty { longRow(shown) }
                        if let status = shown.status {
                            let hidden = model.held != nil || model.status == nil
                            statusLine(status, fixes: shown.fixes, reading: shown.reading, recoveryAction: shown.recoveryAction, modulus: shown.modulus,
                                       cofactorDigits: model.partialDigits)
                                .opacity(hidden ? 0 : 1)
                                .disabled(hidden)
                                .allowsHitTesting(!hidden)
                                .accessibilityHidden(hidden)
                        }
                        if !shown.forms.isEmpty || !shown.moreForms.isEmpty {
                            formsLine(shown).e2eView("forms")
                        } else if shown.slotCondition != nil {
                            formNote(shown.note, condition: shown.slotCondition,
                                     readWithAnswer: shown.spokenConditions != nil || shown.precisionSpeech != nil)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.horizontal, Theme.barInset)
                                .padding(.bottom, Theme.rowInset)
                        }
                    }
                    if let warning = model.recentWarning { statusLine(.warning(AttributedString(warning))) }
                    if !shown.variables.isEmpty && !shown.footer.showsSuggestions {
                        scopeLine(shown.variables)
                            .e2eView("scope")
                            .disabled(model.held != nil)
                    }
                    footer(shown.footer)
                        .disabled(model.held != nil)
                        .allowsHitTesting(model.held == nil)
                        .accessibilityHidden(model.held != nil)
                    suggestionList(shown.footer)
                }
            }
            .frame(width: model.barWidth)
            .fixedSize(horizontal: false, vertical: true)   // min = ideal = max: the window takes the ideal height
            // Progress can replace the result without collapsing the card before publication.
            .frame(minHeight: model.progressCardHeight, alignment: .top)
            // Reserve the old paper size through a burst without retaining its old answer after the hold ends.
            .frame(height: model.reservedCardHeight, alignment: .top)
            .clipped()
        }
        #if DEBUG
        .transformEnvironment(\.displayScale) { if E2E.enabled { $0 = E2E.snapshotScale } }
        #endif
        .onChange(of: model.focusedSurface) { _, surface in
            if surface != .help && surface != .menu { focus = surface }
        }
        .onChange(of: focus) { _, surface in
            if let surface, !model.helpIsOpen, model.menuInitiator == nil { model.keyboardFocus = surface }
        }
        .background {
            if shown.showsResult, !model.helpIsOpen, !shown.answer.isEmpty, shown.plot == nil {
                answerView(shown, inline: true).hidden().accessibilityHidden(true)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { answerSize = $0 }
            }
        }
        .background {
            if measureConnector {
                InputMath(source: shown.input, size: inputSize, logReading: model.logReading,
                          variables: Set(model.variables.map(\.name)), caretIsXOR: model.math.caretIsXOR,
                          wordSpans: model.wordSpans)
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: ConnectorMeasure.self) {
                        ConnectorMeasure(source: shown.input, size: measurementSize, width: $0.size.width + 2)
                    } action: { connectorMeasure = $0 }
            }
        }
        .background {
            paper.contentShape(.rect(cornerRadius: Theme.panelRadius))
                .gesture(BarDragSurface())
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius).strokeBorder(Theme.edge, lineWidth: Theme.hairline).allowsHitTesting(false))
        .onChange(of: model.status) {
            if !model.isSearchingHelp, let status = model.status {
                let text = String(statusText(status).characters)
                let key = status.isWorking ? "Command period" : "Command Return"
                var announcement = AttributedString(model.statusActionAccessibilityName.map { "\(text), \($0), \(key)" } ?? text)
                // An error interrupts; a reading or warning waits its turn.
                announcement.accessibilitySpeechAnnouncementPriority = status.isError ? .high : .default
                AccessibilityNotification.Announcement(announcement).post()
            }
        }
        .onChange(of: hint) {
            if let hint { AccessibilityNotification.Announcement("\(hint.entry.name), \(hint.label)").post() }
        }
        .onChange(of: model.isSearchingHelp ? nil : model.highlightedSuggestion?.announcementKey) {
            model.announceSuggestion()
        }
        .task(id: model.helpPage == .basics ? model.math : nil) {
            if model.helpPage == .basics { await model.loadHelpExamples() }
        }
        .task(id: ExampleRequest(expression: model.isSearchingHelp ? nil : model.exampleExpression, math: model.math)) {
            if !model.isSearchingHelp, let expression = model.exampleExpression { await model.loadExample(expression) }
        }
        .task(id: ExampleRequest(expression: model.input.isEmpty && model.recent.isEmpty ? "" : nil, math: model.math)) {
            if model.input.isEmpty, !model.isSearchingHelp { await model.loadExamples() }
        }
    }

    private var visibleScreenHeight: CGFloat {
        model.barVisibleHeight ?? NSScreen.main?.visibleFrame.height ?? 800
    }

    private var helpScreenHeight: CGFloat {
        #if DEBUG
        if E2E.enabled, model.barVisibleHeight == nil { return E2E.helpScreenHeight }
        #endif
        return visibleScreenHeight
    }

    // Report an integral height for window sizing and fill the current host during placement.
    // This keeps the card at the top even if AppKit is one layout pass behind its new size.
    private struct CardHeight: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let card = subviews.first else { return .zero }
            let size = card.sizeThatFits(proposal)
            if let height = proposal.height, height.isFinite, height > 0 {
                return CGSize(width: size.width, height: height)
            }
            return CGSize(width: size.width, height: ceil(size.height))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                                  proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }

    // Preserve the field's baseline as well as its height while the old answer is still beside it.
    private struct InputLine: Layout {
        let held: Bool

        struct Metrics {
            let height: CGFloat
            let baseline: CGFloat
        }

        func makeCache(subviews: Subviews) -> Metrics? { nil }
        // Keep the last placement when SwiftUI invalidates the new preview's layout.
        func updateCache(_ cache: inout Metrics?, subviews: Subviews) {}

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics?) -> CGSize {
            let height = held ? cache?.height : nil
            let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: height))
            return CGSize(width: size.width, height: height ?? size.height)
        }

        func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                               subviews: Subviews, cache: inout Metrics?) -> CGFloat? {
            guard guide == .firstTextBaseline else { return nil }
            if held, let cache { return cache.baseline }
            return subviews[0].dimensions(in: ProposedViewSize(width: bounds.width, height: nil))[guide]
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics?) {
            let size = ProposedViewSize(width: bounds.width, height: held ? cache?.height : nil)
            let dimensions = subviews[0].dimensions(in: size)
            let baseline = dimensions[VerticalAlignment.firstTextBaseline]
            let offset = held ? (cache?.baseline ?? baseline) - baseline : 0
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + offset), anchor: .topLeading, proposal: size)
            if !held { cache = Metrics(height: dimensions.height, baseline: baseline) }
        }
    }

    private struct PreviewFit: Equatable, Sendable {
        let source: String
        let held: Bool
        let fits: Bool
    }

    private struct ConnectorMeasure: Equatable, Sendable {
        let source: String
        let size: CGFloat
        let width: CGFloat
    }

    private struct ExampleRequest: Equatable {
        let expression: String?
        let math: MathOptions
    }

    private var scale: CGFloat { model.textSize.scale }
    private var inputSize: CGFloat { Theme.inputSize * scale }
    private var bodySize: CGFloat { Theme.bodySize * scale }
    private var buttonSize: CGFloat { Theme.buttonSize * scale }
    private var formSize: CGFloat { Theme.formSize * scale }
    private var hintSize: CGFloat { Theme.hintSize * scale }
    private var relationSize: CGFloat { Theme.relationSize * scale }
    private var longLine: CGFloat { Theme.longAnswerLine * scale }
    private var longHeight: CGFloat {
        min(Theme.longAnswerHeight * scale, 320, model.barVisibleHeight.map { $0 / 2 } ?? 320)
    }
    private var recentHeight: CGFloat { Theme.recentRowHeight * scale }
    private var visibleRecentRows: Int { scale > 1.5 ? 3 : scale > 1 ? 4 : 6 }

    private func usesConnectorLayout(_ shown: BarModel.Shown) -> Bool {
        guard shown.input.utf16.count <= Reading.previewLimit,
              !model.helpIsOpen else { return false }
        return shown.rewriteRequested || model.wordSpans.contains { $0.kind == .formWord || $0.kind == .filler } ||
            Reading.hasDisplayConnector(shown.input)
    }

    private func answerNeedsSeparateRow(_ shown: BarModel.Shown, connector: Bool, useMeasured: Bool = true) -> Bool {
        let closedSum = if case .closedSum = shown.tree { true } else { false }
        guard connector || shown.form == .binaryWidth || shown.forms.contains(.weeksDays) || scale > 1 &&
                (shown.forms.contains(.residues) || shown.rewriteRequested || shown.form == .series || closedSum || shown.checkedIntegral),
              shown.input.utf16.count <= Reading.previewLimit else {
            return false
        }
        let inputWidth = if connector, useMeasured, let connectorMeasure, model.isAppending,
                            connectorMeasure.source == shown.input, connectorMeasure.size == inputSize {
            connectorMeasure.width
        } else {
            (shown.input as NSString).size(withAttributes: [.font: Theme.appKitMath(inputSize)]).width
        }
        let fullField = model.barWidth - 2 * Theme.barInset - Theme.gutterWidth * scale - Theme.rowGap
        let relation = ("=" as NSString).size(withAttributes: [.font: Theme.appKitMath(relationSize)]).width
            + 2 * relationSize * Theme.relationSpace
        let copy = shown.hasCopy ? Theme.hit * scale + Theme.rowGap - 6 : 0
        let inlineField = fullField - answerSize.width - relation - Theme.rowGap - copy
        return (connector || inputWidth <= fullField) && inputWidth > inlineField
    }

    private func answerLabel(_ shown: BarModel.Shown) -> String {
        let value = model.held == nil ? model.spokenAnswer :
            [shown.tree?.spoken ?? shown.answer, shown.spokenConditions, shown.precisionSpeech].compactMap { $0 }.joined(separator: ", ")
        let label: String
        if let summary = shown.summary { label = summary }
        else if answerOwnsRelation(shown) { label = value }
        else if value.contains("…"), let digits = model.partialDigits {
            label = "Partial: " + value.replacingOccurrences(of: "…", with: "a \(digits)-digit unfactored cofactor")
        } else { label = shown.approximate ? value : "Equals " + value }
        let prefix = shown.stale ? "Previous answer. " : ""
        return prefix + label
    }

    private func answerOwnsRelation(_ shown: BarModel.Shown) -> Bool {
        if shown.summary != nil { return true }
        if case .solutions = shown.tree { return true }
        if case .affineSolution(let names, _, _, _, _) = shown.tree { return !names.isEmpty }
        if case .solutionSet = shown.tree { return true }
        if case .interval = shown.tree { return true }
        if case .realSet = shown.tree { return true }
        if case .lineFit = shown.tree { return true }
        if shown.form == .congruence || shown.form == .bezout { return true }
        return false
    }

    private func answerFont(_ shown: BarModel.Shown) -> Font { shown.form.isCode ? Theme.mono(inputSize) : Theme.math(Theme.answerSize * scale) }

    private func answerView(_ shown: BarModel.Shown, inline: Bool = false) -> some View {
        Group {
            if shown.plot != nil { EmptyView() }
            else if let summary = shown.summary { Text(summary).font(.system(size: bodySize)).e2eGlyph(summary) }
            else if let tree = shown.tree { MathView(node: tree, size: Theme.answerSize * scale, baselineLayout: inline,
                                                           leadingFraction: shown.form.isPolynomial && !inline, muted: shown.stale) }
            else { Text(shown.answer).font(answerFont(shown)).e2eGlyph(shown.answer) }
        }
        .foregroundStyle(shown.stale ? Theme.ink3 : Theme.ink)
        .fixedSize()
    }

    /// Long numbers wrap at their digit groups. Large structured math scrolls inside the same height limit.
    private func longRow(_ shown: BarModel.Shown) -> some View {
        let copyWidth = shown.hasCopy ? Theme.hit * scale + Theme.rowGap - 6 : 0
        let width = model.barWidth - 2 * Theme.barInset - Theme.gutterWidth * scale - Theme.rowGap - copyWidth
        let wrapAffineTerms = if case .affineSolution(_, let parameters, _, _, _) = shown.tree {
            !parameters.isEmpty && answerSize.width > width
        } else { false }
        let wrapContinuedFraction = shown.form == .continuedFraction && answerSize.width > width
        return HStack(alignment: .top, spacing: Theme.rowGap) {
            Text(answerOwnsRelation(shown) ? "" : shown.approximate ? "≈" : "=")
                .font(Theme.math(relationSize))
                .foregroundStyle(shown.stale ? Theme.ink3 : Theme.fnc)
                .frame(width: Theme.gutterWidth * scale, height: longLine)
                .accessibilityHidden(true)
            Group {
                if let text = (model.held == nil ? model.longText : shown.long) ?? (shown.tree == nil ? shown.answer : nil) {
                    ScrollView {
                        Text(text)
                            .font(answerFont(shown))
                            .lineSpacing(4)
                            .e2eGlyph(text, region: "answer")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollIndicators(.never)
                    .frame(maxHeight: longHeight)
                    .fixedSize(horizontal: false, vertical: true)
                } else if case .lineFit(_, _, nil, _) = shown.tree, let tree = shown.tree {
                    ScrollView {
                        ViewThatFits(in: .horizontal) {
                            MathView(node: tree, size: Theme.answerSize * scale, muted: shown.stale).fixedSize()
                            ScrollView(.horizontal) {
                                MathView(node: tree, size: Theme.answerSize * scale, muted: shown.stale, stackedFit: true)
                                    .fixedSize()
                            }
                            .scrollIndicators(.never)
                        }
                        .e2eGlyphs("answer")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollIndicators(.never)
                    .frame(maxHeight: longHeight)
                    .fixedSize(horizontal: false, vertical: true)
                } else if (shown.form == .series || wrapAffineTerms || wrapContinuedFraction), let tree = shown.tree {
                    ScrollView([.horizontal, .vertical]) {
                        MathView(node: tree, size: Theme.answerSize * scale, muted: shown.stale)
                            .wrappedTerms(width: width).e2eGlyphs("answer")
                    }
                    .scrollIndicators(wrapContinuedFraction ? .automatic : .never)
                    .defaultScrollAnchor(.topLeading)
                    .frame(maxHeight: longHeight)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView([.horizontal, .vertical]) { answerView(shown).e2eGlyphs("answer") }
                        .scrollIndicators(.never)
                        .defaultScrollAnchor(.topLeading)
                        .frame(height: min(max(answerSize.height, longLine), longHeight))
                }
            }
            .foregroundStyle(shown.stale ? Theme.ink3 : Theme.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(answerLabel(shown))
            if shown.hasCopy {
                copyButton.frame(height: longLine).disabled(model.held != nil).accessibilityHidden(model.held != nil)
            }
        }
        .padding(.horizontal, Theme.barInset)
        .padding(.bottom, 10)
    }

    private func inputRow(_ shown: BarModel.Shown, isLong: Bool, connector: Bool) -> some View {
        let showResult = shown.showsResult && !model.helpIsOpen
        let baselineFromCenter = MathView.baselineFromCenter(inputSize)
        return HStack(alignment: .firstTextBaseline, spacing: Theme.rowGap) {
            Group {
                if model.isSearchingHelp {
                    Image(systemName: "magnifyingglass").font(.system(size: Theme.bodySize * scale))
                        .foregroundStyle(Theme.ink3)
                } else {
                    Glyph.prompt.stroke(Theme.ink3, style: Glyph.stroke(1.8))
                }
            }
                .frame(width: Theme.gutterWidth * scale, height: Theme.gutterWidth * scale)
                .frame(height: Theme.hit * scale)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + baselineFromCenter }
                .e2eBaseline("prompt-baseline")
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            inputField(isLong: isLong, connector: connector,
                       canWrap: isLong || !showResult || shown.answer.isEmpty)
            if model.isSearchingHelp, !model.helpQuery.isEmpty {
                Button { model.clearHelpField?() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: Theme.buttonSize * scale))
                        .foregroundStyle(Theme.ink3)
                        .frame(width: Theme.hit * scale, height: Theme.hit * scale)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Library search")
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + baselineFromCenter }
            } else if model.helpPage == .basics {
                Button(action: model.cycleHelp) {
                    Text("⌘? Library")
                        .font(.system(size: Theme.hintSize * scale))
                        .foregroundStyle(Theme.ink3)
                        .frame(minWidth: Theme.hit, minHeight: Theme.hit)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Library")
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + baselineFromCenter }
            } else if showResult, shown.plot != nil {
                copyButton.alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + baselineFromCenter }
                    .disabled(model.held != nil || !model.canCopyResult)
                    .accessibilityHidden(model.held != nil)
            } else if showResult && !shown.answer.isEmpty && !isLong {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if !answerOwnsRelation(shown) {
                        Text(shown.approximate ? "≈" : "=")
                            .font(Theme.math(relationSize))
                            .foregroundStyle(shown.stale ? Theme.ink3 : Theme.fnc)
                            .padding(.horizontal, relationSize * Theme.relationSpace)
                    }
                    answerView(shown, inline: true).e2eBaseline("answer-baseline").e2eGlyphs("answer")
                }
                .fixedSize()   // the answer never gives way to the text field: = included
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(answerLabel(shown))
                if shown.hasCopy {
                    copyButton.alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + baselineFromCenter }
                        .disabled(model.held != nil).accessibilityHidden(model.held != nil)
                }
            }
        }
        .frame(minHeight: Theme.barRowMinimum)
        .padding(.vertical, Theme.rowInset)
        .padding(.horizontal, Theme.barInset)
    }

    private func inputField(isLong: Bool, connector: Bool, canWrap: Bool) -> some View {
        let searching = model.isSearchingHelp
        let wave = searching ? nil : model.layoutDiagnostic?.range
        let waveVisible = !searching && model.diagnostic?.range != nil
        let ghost = searching ? "" : model.ghost
        let rawTail = ghost.isEmpty || wave != nil ? "" : model.completionPrefix
        let source = searching ? model.helpQuery : model.input
        let binding = searching ? $model.helpQuery : $model.input
        let selection = searching ? $model.helpQuerySelection : $model.inputSelection
        let wordSpans = searching ? [] : model.wordSpans
        let names = searching ? [] : Set(model.variables.map(\.name))
        let shortInput = !searching && !source.isEmpty && source.utf16.count <= Reading.previewLimit && !model.isComposing
        let syntax = shortInput && (model.isAppending && wave == nil && ghost.isEmpty || Reading.mayContainRepetend(source)
                                   || source.contains(where: { "．٫）".contains($0) }))
            ? InputSyntax(source, logReading: model.logReading, variables: names, caretIsXOR: model.math.caretIsXOR,
                          wordSpans: wordSpans) : nil
        let candidate = shortInput && model.isAppending && (connector || wave != nil || !ghost.isEmpty || syntax?.hasFormatting == true)
        let held = !searching && model.held != nil
        let editorFont = searching ? NSFont.systemFont(ofSize: inputSize) : Theme.appKitMath(inputSize)
        let editorHeight = Self.editorMetrics.defaultLineHeight(for: editorFont)
        let editorBaseline = Self.editorMetrics.defaultBaselineOffset(for: editorFont)
        let rawWidth = candidate ? (source as NSString).size(withAttributes: [.font: editorFont]).width : 0
        // Math formatting can shorten the source, so trust its measured fit for connectors.
        let canCompact = connector && wave == nil && rawTail.isEmpty
        let visible = candidate && previewFits && (canCompact || rawWidth <= fieldWidth)
        #if DEBUG
        let drawCaret = focus == .input || E2E.measuresCaret
        #else
        let drawCaret = focus == .input
        #endif
        return InputLine(held: held) {
            ZStack(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                TextField("", text: binding, selection: selection)
                    .accessibilityLabel(searching ? "Search Library" : source.utf16.count <= Reading.previewLimit && Reading.openMatrix(source) ? "Expression, open matrix" : !waveVisible ? "Expression" : "Expression, error")
                    .accessibilityCustomContent(AccessibilityCustomContentKey("Reading"), searching ? nil : model.readingContent.map { Text(verbatim: $0) })
                    .textFieldStyle(.plain)
                    .font(searching ? .system(size: inputSize) : Theme.math(inputSize))
                    // The single-line AppKit editor can keep its old height after its font changes.
                    .frame(height: editorHeight, alignment: .top)
                    .alignmentGuide(.firstTextBaseline) { _ in editorBaseline }
                    .foregroundStyle(visible ? Color.clear : Theme.ink2)
                    .tint(Theme.accent)
                    .focused($focus, equals: .input)
                    .e2eBaseline("field-baseline")
                    .onChange(of: visible && focus == .input, initial: true) { _, hidden in model.hideCaret?(hidden) }
                    .onChange(of: isLong) { model.keepCaretVisible?() }
                    .onChange(of: inputSize) { model.keepCaretVisible?() }
                    .onChange(of: model.reservedCardHeight != nil) { _, reserved in
                        if !reserved { model.keepCaretVisible?() }
                    }
                    .background(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                        if source.isEmpty {
                            Text(searching ? "Search Library" : "Type math")
                                .font(.system(size: inputSize)).foregroundStyle(Theme.ink3).accessibilityHidden(true)
                        }
                    }
                if candidate {
                    ViewThatFits(in: held ? [.horizontal, .vertical] : .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            InputMath(source: String(source.dropLast(rawTail.count)), size: inputSize, logReading: model.logReading,
                                      variables: names, wave: wave, waveVisible: waveVisible, caretIsXOR: model.math.caretIsXOR,
                                      wordSpans: wordSpans)
                                .foregroundStyle(Theme.ink2)
                                .e2eBaseline("math-baseline", active: visible)
                                .e2eGlyph("input-math", region: "input-math", active: visible)
                                .e2eGlyphs("input", active: visible)
                            if !rawTail.isEmpty {
                                Text(rawTail).font(Theme.math(inputSize)).foregroundStyle(Theme.ink)
                            }
                            if drawCaret {
                                typesetCaret(visible: visible)
                            }
                            if !ghost.isEmpty {
                                Text(ghost).font(Theme.math(inputSize)).foregroundStyle(Theme.ink3)
                                    .e2eView("ghost")
                            }
                        }
                        .fixedSize()
                        .frame(minWidth: canCompact ? nil : rawWidth, alignment: .leading)
                        if canWrap, canCompact, !held, fieldWidth > 0, let syntax {
                            MathView(node: .multiply(syntax.nodes), size: inputSize, inputLayout: true, baselineLayout: true)
                                .wrappedInput(width: fieldWidth) {
                                    if drawCaret { typesetCaret(visible: visible) }
                                }
                                .foregroundStyle(Theme.ink2)
                                .e2eGlyphs("input", active: visible)
                        }
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .transaction { $0.animation = nil; $0.disablesAnimations = true }
                    .onGeometryChange(for: PreviewFit.self) { frame in
                        PreviewFit(source: source, held: held, fits: frame.size.height > 0)
                    } action: { fit in
                        if fit.source == model.input, fit.held == (model.held != nil) { previewFits = fit.fits }
                    }
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if fieldWidth > 0 { model.keepCaretVisible?() }
            fieldWidth = width
        }
    }

    private func typesetCaret(visible: Bool) -> some View {
        let font = Theme.appKitMath(inputSize)
        let ascent = font.ascender.rounded()
        return Rectangle().fill(Theme.accent)
            .frame(width: 2, height: font.ascender - font.descender)
            .e2eGlyph("caret", region: "caret", active: visible)
            .alignmentGuide(.firstTextBaseline) { _ in ascent }
    }

    @ViewBuilder private func footer(_ footer: BarModel.Footer) -> some View {
        switch footer {
        case .none: EmptyView()
        case .matrix:
            let semicolon = Text(";").font(Theme.mono(hintSize))
            let bracket = Text("]").font(Theme.mono(hintSize))
            Text("space or comma between entries · \(semicolon) new row · \(bracket) to finish")
                .font(.system(size: hintSize))
                .foregroundStyle(Theme.ink3)
                .frame(minHeight: Theme.hit)
                .padding(.leading, Theme.textColumn)
                .padding(.bottom, Theme.rowInset)
                .e2eView("matrix-hint")
        case .hint(let hint): argumentHint(hint).e2eView("argument")
        case .recent: recentList
        case .suggestions: EmptyView()
        }
    }

    private func suggestionList(_ footer: BarModel.Footer) -> some View {
        let content: ([Suggestion], String?, String?, Answer?, Bool) = switch footer {
        case let .suggestions(rows, selected, source, answer, acceptsTab): (rows, selected, source, answer, acceptsTab)
        default: ([], nil, nil, nil, false)
        }
        let (rows, selected, source, answer, acceptsTab) = content
        let firstRecent = rows.first(where: \.isRecent)?.id
        let liveIDs = model.held == nil ? nil : Set(model.suggestions.map(\.id))
        let options = VStack(alignment: .leading, spacing: 2) {
            if !rows.isEmpty {
                Rectangle().fill(Theme.line).frame(height: Theme.hairline)
                    .padding(.bottom, 6)
                    .accessibilityHidden(true)
            }
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    if case .recent(let entry) = row {
                        if row.id == firstRecent {
                            Text("Recent")
                                .font(.system(size: hintSize, weight: .semibold))
                                .foregroundStyle(Theme.ink3)
                                .padding(.leading, Theme.textColumn - Theme.recentListInset)
                                .padding(.top, 8)
                                .padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                        } else { suggestionRule }
                        recentOption(entry, selected: row.id == selected) { model.acceptSuggestion(row) }
                            .e2eView("row:recent:\(entry.input)")
                    } else {
                        if row.id != rows.first?.id { suggestionRule }
                        suggestionOption(row, selected: row.id == selected, source: row.id == selected ? source : nil,
                                         answer: row.id == selected ? answer : nil)
                            .e2eView("row:\(row.id)")
                    }
                }
                .allowsHitTesting(liveIDs?.contains(row.id) ?? true)
                .accessibilityHidden(liveIDs?.contains(row.id) == false)
            }
        }
        let targetRows = rows.first.map {
            switch $0 {
            case .form, .unit(_, .some): true
            default: false
            }
        } ?? false
        return VStack(alignment: .leading, spacing: 2) {
            if scale > 1.5, targetRows {
                ScrollViewReader { scroll in
                    ScrollView { options }
                        .frame(maxHeight: max(150, min(320, visibleScreenHeight * 0.48)))
                        .fixedSize(horizontal: false, vertical: true)
                        .onChange(of: selected) {
                            if let selected { scroll.scrollTo(selected) }
                        }
                }
            } else {
                options
            }
            if !rows.isEmpty {
                Text(model.keyboardFocus == .suggestions ? "↩ accept · ↑↓ choose · esc dismiss"
                     : acceptsTab && !model.nativeKeyboardNavigation ? "⇥ accept · ↑↓ choose · esc dismiss"
                     : "↑↓ choose · esc dismiss")
                    .font(.system(size: hintSize))
                    .foregroundStyle(Theme.ink3)
                    .frame(minHeight: Theme.hit)
                    .padding(.leading, Theme.textColumn - Theme.recentListInset)
                    .padding(.top, 6)
                    .padding(.bottom, Theme.rowInset)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Theme.recentListInset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
        .focusable(!rows.isEmpty && model.held == nil)
        .focused($focus, equals: .suggestions)
        .accessibilityHidden(rows.isEmpty)
        .e2eView("suggestions")
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
    }

    private var suggestionRule: some View {
        Rectangle().fill(Theme.line).frame(height: Theme.hairline)
            .padding(.leading, Theme.textColumn - Theme.recentListInset)
            .padding(.trailing, 8)
            .accessibilityHidden(true)
    }

    private func suggestionOption(_ row: Suggestion, selected: Bool, source: String?, answer: Answer?) -> some View {
        let formRow = if case .form = row { true } else { false }
        let formPreview = formRow ? row.preview : nil
        return Button {
            model.acceptSuggestion(row)
            focus = .input
        } label: {
            let layout = scale > 1.5 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    switch row {
                    case .library(let entry):
                        signature(entry)
                    case .unit(let unit, _):
                        Text(unit.symbol).font(Theme.math(bodySize))
                    case .form(let word, _, _):
                        Text(word.canonical).font(.system(size: bodySize))
                    case .variable(let definition):
                        Text(MathView.mathItalic(definition.name)).font(Theme.math(bodySize))
                            .e2eGlyph(definition.name).e2eGlyphs("variable:\(definition.name)")
                    case .recent:
                        EmptyView()
                    }
                    if let formPreview {
                        HStack(spacing: buttonSize * Theme.relationSpace) {
                            Text(formPreview.approximate ? "≈" : "=")
                                .font(Theme.math(buttonSize))
                                .foregroundStyle(Theme.fnc)
                                .accessibilityHidden(true)
                            previewValue(formPreview, size: buttonSize, inlineFractions: false,
                                         literal: row.insertion == "latex" || row.insertion == "code")
                        }
                    } else if let source, !formRow {
                        HStack(spacing: buttonSize * Theme.relationSpace) {
                            if let answer, !answer.isError, !answer.text.isEmpty {
                                ViewThatFits(in: .horizontal) {
                                    InputMath(source: source, size: buttonSize, logReading: answer.logReading, compact: true,
                                              wordSpans: answer.wordSpans)
                                    Text(source).lineLimit(2).e2eGlyph(source)
                                }
                                Text(answer.approximate ? "≈" : "=").e2eGlyph(answer.approximate ? "≈" : "=").accessibilityHidden(true)
                                previewValue(answer, size: buttonSize)
                            }
                        }
                        .font(Theme.math(buttonSize))
                        .foregroundStyle(Theme.ink2)
                        .e2eGlyphs("example:\(row.id)")
                        .e2eView("example:\(row.id)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(row.description)
                    .font(.system(size: formSize))
                    .foregroundStyle(selected && !formRow ? Theme.ink2 : Theme.ink3)
            }
            .foregroundStyle(Theme.ink)
            .lineLimit(scale == 1 ? 1 : 3)
            .padding(.leading, Theme.textColumn - Theme.recentListInset)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .frame(minHeight: (formRow ? formPreview == nil : source == nil) ? recentHeight : recentHeight + 18)
            .background(Theme.pick.opacity(selected ? 1 : 0), in: .rect(cornerRadius: Theme.recentRowRadius))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func previewValue(_ answer: Answer, size: CGFloat, inlineFractions: Bool = true, literal: Bool = false) -> some View {
        let summary = BarModel.largeAnswerSummary(answer.text, digits: answer.decimalDigitCount)
        return ViewThatFits(in: .horizontal) {
            if let summary { Text(summary).font(.system(size: size)).e2eGlyph(summary) }
            else {
                if let tree = answer.tree { MathView(node: tree, size: size, inlineFractions: inlineFractions) }
                Text(answer.text).font(literal ? Theme.mono(size) : Theme.math(size)).e2eGlyph(answer.text)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary ?? answer.spoken)
    }

    private func signatureText(_ name: String) -> AttributedString {
        var text = AttributedString(name)
        text.foregroundColor = Theme.fnc
        return text
    }

    private func signature(_ entry: LibraryEntry, active: Int? = nil) -> some View {
        var text = entry.arguments.isEmpty ? AttributedString(MathView.mathItalic(entry.name)) : signatureText(entry.name)
        if !entry.arguments.isEmpty {
            text += AttributedString("(")
            for (i, arg) in entry.arguments.enumerated() {
                if i > 0 { text += AttributedString(", ") }
                var argument = AttributedString(MathView.mathItalic(arg))
                argument.foregroundColor = active == nil || active == i ? Theme.ink : Theme.ink3
                text += argument
            }
            text += AttributedString(")")
        }
        return Text(text).font(Theme.math(bodySize))
    }

    private func argumentHint(_ hint: ArgumentHint) -> some View {
        HStack {
            if hint.showOverloads {
                ForEach(LibraryEntry.inverseCompletions, id: \.id) { entry in
                    signature(entry, active: hint.index)
                }
            } else {
                signature(hint.entry, active: min(hint.index, hint.entry.arguments.count - 1))
            }
            Spacer(minLength: 0)
            if let note = hint.note {
                let argument = Text(MathView.mathItalic(hint.argument)).font(Theme.math(formSize))
                Text("\(argument) \(note)").font(.system(size: hintSize))
            }
        }
        .foregroundStyle(Theme.ink3)
        .frame(minHeight: Theme.hit)
        .padding(.leading, Theme.textColumn)
        .padding(.trailing, Theme.barInset)
        .padding(.bottom, Theme.rowInset)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(hint.showOverloads ? hint.label : "\(hint.entry.template), \(hint.label)")
    }

    private var recentList: some View {
        let rows = model.recentRows
        let chosen = model.chosenRecent?.id
        let isHistory = !model.recent.isEmpty
        let separatorHeight = 4 + Theme.hairline
        return Group {
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle().fill(Theme.line).frame(height: Theme.hairline)
                    if isHistory {
                        Text("Recent")
                            .font(.system(size: hintSize, weight: .semibold))
                            .foregroundStyle(Theme.ink3)
                            .padding(.leading, Theme.textColumn - Theme.recentListInset)
                            .padding(.top, 8)
                            .padding(.bottom, 6)
                            .accessibilityHidden(true)
                    } else {
                        Spacer().frame(height: 8)
                    }
                    if rows.count <= visibleRecentRows {
                        VStack(spacing: 0) {
                            recentOptions(rows, chosen: chosen, separatorHeight: separatorHeight)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(isHistory ? "Recent" : "Examples")
                    } else {
                        ScrollViewReader { scroll in
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    recentOptions(rows, chosen: chosen, separatorHeight: separatorHeight)
                                }
                            }
                            .scrollIndicators(.never)
                            .frame(height: CGFloat(visibleRecentRows) * (recentHeight + separatorHeight) - separatorHeight)
                            .accessibilityLabel(isHistory ? "Recent" : "Examples")
                            .onChange(of: chosen) {
                                if let chosen { scroll.scrollTo(chosen) }
                            }
                        }
                    }
                    Text(chosen == nil ? "↑↓ choose · ↩ use · ⌘? help" : isHistory ? "↩ use · ⌘⌫ remove · esc dismiss" : "↩ use · esc dismiss")
                        .accessibilityLabel(chosen == nil ? "Up or down to choose, Return to use, Command question mark for Help"
                            : isHistory ? "Return to use, Command Delete to remove, Escape to dismiss" : "Return to use, Escape to dismiss")
                    .font(.system(size: hintSize))
                    .foregroundStyle(Theme.ink3)
                    .frame(minHeight: Theme.hit)
                    .padding(.leading, Theme.textColumn - Theme.recentListInset)
                    .padding(.trailing, Theme.barInset - Theme.recentListInset)
                    .padding(.top, 8)
                    .padding(.bottom, Theme.rowInset)
                }
                .padding(.horizontal, Theme.recentListInset)
            }
        }
    }

    private func recentOptions(_ rows: [RecentEntry], chosen: UUID?, separatorHeight: CGFloat) -> some View {
        ForEach(rows) { row in
            VStack(spacing: 0) {
                if row.id != rows.first?.id {
                    Rectangle().fill(Theme.line)
                        .frame(height: Theme.hairline)
                        .padding(.leading, Theme.textColumn - Theme.recentListInset)
                        .padding(.trailing, 8)
                        .frame(height: separatorHeight)
                        .accessibilityHidden(true)
                }
                recentOption(row, selected: row.id == chosen)
            }
        }
    }

    private func recentOption(_ row: RecentEntry, selected: Bool, accept: (() -> Void)? = nil) -> some View {
        Button {
            if let accept { accept() } else { model.reuse(row) }
            focus = .input
        } label: {
            HStack(spacing: 16) {
                ViewThatFits {
                    InputMath(source: row.input, size: bodySize, logReading: row.logReading, compact: true,
                              wordSpans: row.wordSpans ?? [])
                    Text(row.input).e2eGlyph(row.input)
                }
                .foregroundStyle(selected ? Theme.ink : Theme.ink3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: recentHeight)
                .clipped()
                HStack(spacing: bodySize * Theme.relationSpace) {
                    if row.approximate { Text("≈").foregroundStyle(Theme.fnc).e2eGlyph("≈") }
                    ViewThatFits {
                        if let tree = row.tree { MathView(node: tree, size: bodySize, inlineFractions: true).fixedSize() }
                        let text = row.text.count > 28 ? row.tree?.exactCopy(.unicode) ?? row.text : row.text
                        if let summary = BarModel.compactValue(Answer(text: text, tree: row.tree)) {
                            Text(summary).e2eGlyph(summary)
                        } else {
                            Text(MathView.grouped(row.text)).e2eGlyph(row.text)
                        }
                    }
                }
                .foregroundStyle(Theme.ink)
                .frame(width: model.barWidth / 2, height: recentHeight, alignment: .trailing)
            }
            .font(Theme.math(bodySize))
            .e2eGlyphs("recent:\(row.input)")
            .lineLimit(scale == 1 ? 1 : 3)
            .padding(.leading, Theme.textColumn - Theme.recentListInset)
            .padding(.trailing, 8)
            .frame(height: recentHeight)
            .background {
                if selected { RoundedRectangle(cornerRadius: Theme.recentRowRadius).fill(Theme.pick) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(ParkedButtonStyle())
        .accessibilityLabel { _ in
            SpokenLabel { InputSyntax(row.input, logReading: row.logReading, wordSpans: row.wordSpans ?? []).spoken + ", " + row.spoken }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Errors, warnings and slow work, inline: the gutter glyph on the 18 pt line, the words on the 52 pt line.
    private func statusLine(_ status: Status, fixes: [InputDiagnostic.Fix] = [], reading: Bool = false, recoveryAction: String? = nil,
                            modulus: String? = nil, cofactorDigits: String? = nil) -> some View {
        let fix = fixes.first
        return HStack(spacing: Theme.rowGap) {
            Group {
                switch status {
                case .error: Glyph.error.stroke(Theme.red, style: Glyph.stroke(1.4))
                case .warning: Glyph.warning.stroke(Theme.warn, style: Glyph.stroke(1.4))
                case .info: Color.clear
                case .working, .workingForm: Enso()
                case .stopped: Glyph.stopped.stroke(Theme.ink3, style: Glyph.stroke(1.4))
                }
            }
            .frame(width: 18 * scale, height: 18 * scale)
            .frame(width: Theme.gutterWidth * scale, height: Theme.hit * scale)
            .accessibilityHidden(true)
            Group {
                if let modulus {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        InputMath(source: modulus, size: bodySize)
                        Text("isn’t prime")
                    }
                } else if reading, let math = String(status.text.characters).firstMatch(of: /^Read as (.+)/)?.1 {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("Read as")
                        InputMath(source: String(math), size: bodySize, linear: true)
                    }
                } else {
                    Text(statusText(status))
                }
            }
                .font(.system(size: bodySize))
                .foregroundStyle(status.color)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let cofactorDigits {
                Text("\(cofactorDigits)-digit unfactored cofactor")
                    .font(.system(size: hintSize))
                    .foregroundStyle(Theme.ink2)
                    .accessibilityHidden(model.answer.contains("…"))
            }
            if let fix {
                Button {
                    model.applyFix()
                    focus = .input
                } label: {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Text(fix.label).font(.system(size: buttonSize))
                            if !fix.example.isEmpty { InputMath(source: fix.example, size: buttonSize, compact: true, linear: reading) }
                        }
                        Text("⌘↩").font(.system(size: hintSize)).foregroundStyle(Theme.ink3)
                    }
                    .foregroundStyle(Theme.ink2)
                    .padding(.horizontal, 8)
                    .frame(minWidth: Theme.hit, minHeight: Theme.hit)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.trailing, -8)
                .help("\(fix.label) \(fix.spokenExample) (⌘↩)")
                .accessibilityLabel(fix.accessibilityName)
                .accessibilityHint("Command Return")
                if fixes.count > 1 {
                    Button { model.openReadings?() } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10 * scale, weight: .semibold))
                            .foregroundStyle(Theme.ink2)
                            .frame(width: Theme.hit, height: Theme.hit)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .focused($focus, equals: .readings)
                    .background(ReadingsAnchor(model: model))
                    .padding(.trailing, -8)
                    .help("Readings")
                    .accessibilityLabel("Readings")
                }
            } else if let label = status.isWorking ? "Stop" : recoveryAction {
                let continuing = !status.isWorking
                let key = continuing ? "⌘↩" : "⌘."
                Button {
                    if continuing { model.applyFix() } else { _ = model.stop() }
                    focus = .input
                } label: {
                    HStack(spacing: 6) {
                        Text(label).font(.system(size: buttonSize)).foregroundStyle(Theme.ink2)
                        Text(key).font(.system(size: hintSize)).foregroundStyle(Theme.ink3)
                    }
                    .padding(.horizontal, 8)
                    .frame(minWidth: Theme.hit, minHeight: Theme.hit)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.trailing, -8)
                .help("\(label) (\(key))")
                .accessibilityLabel(continuing ? label : BarModel.stopAccessibilityName)
                .accessibilityHint(continuing ? "Command Return" : "Command period")
            }
        }
        .padding(.horizontal, Theme.barInset)
        .padding(.bottom, Theme.rowInset)
    }

    private func scopeLine(_ variables: [SessionScope.Definition]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 20) {
                ForEach(variables, id: \.name) { variable in
                    Button {
                        model.insertVariable(variable.name)
                        focus = .input
                    } label: {
                        HStack(spacing: bodySize * Theme.relationSpace) {
                            Text(MathView.mathItalic(variable.name)).font(Theme.math(bodySize)).e2eGlyph(variable.name)
                            Text("=").font(Theme.math(bodySize)).e2eGlyph("=")
                            if let summary = BarModel.compactValue(variable.answer) {
                                Text(summary).font(Theme.math(bodySize)).e2eGlyph(summary)
                            } else {
                                previewValue(variable.answer, size: bodySize)
                            }
                        }
                        .foregroundStyle(Theme.ink3)
                        .e2eGlyphs("scope:\(variable.name)")
                        .frame(minWidth: Theme.hit, minHeight: Theme.hit)
                        .contentShape(.rect)
                    }
                    .buttonStyle(ParkedButtonStyle())
                    .accessibilityLabel("Insert \(variable.name)")
                    .accessibilityValue(BarModel.largeAnswerSummary(variable.answer.text, digits: variable.answer.decimalDigitCount) ?? variable.answer.text)
                }
            }
        }
        .scrollIndicators(.never)
        .padding(.leading, Theme.textColumn)
        .padding(.trailing, Theme.barInset)
        .padding(.bottom, Theme.rowInset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Variables")
    }

    private func statusText(_ status: Status) -> AttributedString {
        status == .working && model.isFactoring ? AttributedString("Factoring…") : status.text
    }

    /// The Settings segmented control and "⇥ next", pulled left so the first label sits on the text line; a note on the right.
    private func formsLine(_ shown: BarModel.Shown) -> some View {
        let count = shown.forms.count + (shown.moreForms.isEmpty ? 0 : 1)
        let pickedMore = shown.moreForms.contains(shown.form)
        let pendingMore = model.pendingForm.map(shown.moreForms.contains) ?? false
        let formFocus = model.keyboardFocus == .forms
        let onlyIntegerForm = shown.form == .list || shown.form == .tuple && count == 1
        let temporal = if case .temporal = shown.tree { true } else { false }
        let singleFixedForm = onlyIntegerForm || model.measurementSource != nil || count == 1 && temporal
        let hint = singleFixedForm ? "" : formFocus ? "← → form" : model.nativeKeyboardNavigation ? "" : "⇥ next"
        return FormsLayout(slotOnOwnLine: scale >= 1.5) {
            ForEach(0..<count, id: \.self) { line in
                RoundedRectangle(cornerRadius: Theme.formTrackRadius).fill(Theme.wash)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .e2eFormTrack(line)
                    .layoutValue(key: FormsLayoutRole.self, value: .track(line))
            }
            ForEach(shown.forms, id: \.self) { form in
                Button { model.select(form) } label: {
                    formChip(shown.title(for: form), selected: form == shown.form, pending: form == model.pendingForm)
                }
                .buttonStyle(ParkedButtonStyle())
                .focusable(false)
                .disabled(model.held != nil)
                .help(model.formTooltip(form, baseTitle: shown.baseTitle))
            }
            if !shown.moreForms.isEmpty {
                let label = if pickedMore { shown.title(for: shown.form) }
                    else if pendingMore, let pending = model.pendingForm { model.title(for: pending) }
                    else { "More" }
                Button { model.openMoreForms?() } label: {
                    formChip(label, selected: pickedMore, pending: pendingMore, disclosure: true)
                }
                .buttonStyle(ParkedButtonStyle())
                .focusable(false)
                .disabled(model.held != nil)
                .help(pickedMore ? model.formTooltip(shown.form, baseTitle: shown.baseTitle) : "More forms")
                .background(MoreFormsAnchor(model: model))
            }
            Text(hint).font(.system(size: hintSize)).foregroundStyle(Theme.ink3)
                .accessibilityHidden(true)
                .layoutValue(key: FormsLayoutRole.self, value: .hint)
            // Keep a layout subview even when the slot is empty.
            ZStack(alignment: .leading) {
                formNote(shown.note, condition: shown.slotCondition,
                         readWithAnswer: shown.spokenConditions != nil || shown.precisionSpeech != nil)
            }
            .help(model.measurementSource ?? "")
            .e2eFormSlot()
            .layoutValue(key: FormsLayoutRole.self, value: .slot)
        }
        .coordinateSpace(name: "form-flow")
        .animation(reduceMotion ? nil : .easeOut(duration: Theme.formDuration), value: shown.form)
        .focusable()
        .focused($focus, equals: .forms)
        .focusEffectDisabled()
        .accessibilityRepresentation {
            VStack {
                if !shown.forms.isEmpty {
                    Picker("Answer form", selection: Binding<AnswerForm?>(
                        get: { shown.forms.contains(shown.form) ? shown.form : nil },
                        set: { if let form = $0 { model.select(form) } }
                    )) {
                        ForEach(shown.formSegments, id: \.form) { chip in
                            Text(chip.label)
                                .accessibilityValue(chip.form == model.pendingForm ? "Pending" : "")
                                .tag(chip.form)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityHint(singleFixedForm ? "" : formFocus || model.nativeKeyboardNavigation
                                       ? "Left and Right Arrow change the form"
                                       : "Tab and Shift Tab change the form")
                }
                if !shown.moreForms.isEmpty {
                    Button("More forms") { model.openMoreForms?() }
                        .accessibilityAddTraits(pickedMore ? .isSelected : [])
                        .accessibilityValue(pickedMore ? model.moreTitle
                                            : pendingMore ? "Pending \(model.pendingForm.map { model.title(for: $0) } ?? "")" : "")
                        .accessibilityHint(formFocus ? "Space or Return opens the menu" : "Opens the menu of additional answer forms")
                }
            }
            .disabled(model.held != nil)
            .accessibilityHidden(!model.formsAccessible)
        }
        .padding(.leading, Theme.textColumn - Theme.formTrackPull)
        .padding(.trailing, Theme.barInset)
        .padding(.bottom, Theme.rowInset)
    }

    private func formChip(_ title: String, selected: Bool, pending: Bool, disclosure: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: formSize, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? Theme.ink : pending ? Theme.pendingLabel : Theme.ink3)
            if disclosure {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9 * scale))
                    .foregroundStyle(Theme.ink3)
                    .accessibilityHidden(true)
            }
        }
        .fixedSize()
        .padding(.horizontal, Theme.formTrackPull - Theme.formTrackInset)
        .padding(.vertical, 4)
        .frame(minWidth: Theme.hit, minHeight: Theme.hit)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: Theme.formThumbRadius)
                    .fill(Theme.seg)
                    .shadow(color: Theme.segShadow, radius: 1, y: 1)
                    .padding(.vertical, 3)
                    .matchedGeometryEffect(id: "form-thumb", in: formThumb)
            }
        }
        .overlay {
            if selected && model.keyboardFocus == .forms {
                RoundedRectangle(cornerRadius: Theme.formThumbRadius)
                    .strokeBorder(Theme.accent, lineWidth: 1)
                    .padding(.vertical, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(.rect)
    }

    @ViewBuilder private func formNote(_ note: String?, condition: String?, readWithAnswer: Bool) -> some View {
        if let note {
            let spoken = if note.hasPrefix("↩ ") { "Return " + note.dropFirst(2) }
                else if note.hasPrefix("≈ ") { "approximately " + note.dropFirst(2) }
                else { note }
            Text(styledSlot(note, condition: condition)).font(.system(size: hintSize)).foregroundStyle(Theme.ink3)
                .lineLimit(note.hasPrefix("↩ ") ? 1 : nil)
                .accessibilityLabel(spoken)
                .accessibilityHidden(readWithAnswer)
                .e2eGlyph(note).e2eGlyphs("note")
                .e2eView("note")
        }
    }

    private func styledSlot(_ text: String, condition: String?) -> AttributedString {
        guard let condition, let range = text.range(of: condition) else { return AttributedString(text) }
        // Copy keeps explicit operators. The slot reads like the adjacent math.
        let shown = condition.replacing(/\b(?:[A-Za-z] \* )+[A-Za-z]\b/) { match in
            match.0.split(separator: " ").filter { $0 != "*" }.map { MathView.mathItalic(String($0)) }.joined()
        }
        var label = AttributedString(text.replacingCharacters(in: range, with: shown))
        if let range = label.range(of: shown) { label[range].font = Theme.math(Theme.conditionSize * scale) }
        return label
    }

    /// Washi: paper over a blur, grain behind the content. Reduce Transparency makes it solid; Increase Contrast drops the grain.
    private var paper: some View {
        ZStack {
            if solidPaper {
                Theme.paperSolid
            } else {
                Rectangle().fill(.regularMaterial)
                Theme.paper
            }
            if contrast != .increased {
                Paper.grain.renderingMode(.template).resizable(resizingMode: .tile)
                    .foregroundStyle(Theme.grainInk)
            }
        }
        .clipShape(.rect(cornerRadius: Theme.panelRadius))
        .accessibilityHidden(true)
    }

    private var solidPaper: Bool {
        #if DEBUG
        if E2E.enabled { return true }
        #endif
        return reduceTransparency
    }

    /// The one copy button: just the icon; ⌘C lives in its tooltip. Copied: the icon snaps into a check.
    private var copyButton: some View {
        let shown = model.shown
        let partial = model.partialDigits != nil && shown.answer.contains("…")
        let label = shown.plot != nil ? "Copy graph as image" : partial ? "Copy partial answer" : "Copy answer"
        return Button { model.copyAnswer() } label: {
            ZStack {
                if model.copied {
                    Glyph.check.stroke(Theme.ink2, style: Glyph.stroke(2.2))
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                } else {
                    Glyph.copy.stroke(Theme.ink2, style: Glyph.stroke(1.8))
                        .transition(.opacity)
                }
            }
            .frame(width: 16 * scale, height: 16 * scale)
            .animation(.easeOut(duration: Theme.copyDuration), value: model.copied)
            .frame(width: Theme.hit * scale, height: Theme.hit * scale)
            .contentShape(.rect)
        }
        .buttonStyle(ParkedButtonStyle(parked: model.held != nil))
        .focused($focus, equals: .copy)
        .padding(.trailing, -6)   // pulled right by its inset so the icon's edge meets the right line
        .help("\(label) (⌘C)")
        .accessibilityLabel(label)
        .accessibilityHint("Command C")
        .accessibilitySortPriority(-1)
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

    static let error = Grid24 { p in
        p.addEllipse(in: CGRect(x: 3, y: 3, width: 18, height: 18))
        p.move(to: CGPoint(x: 12, y: 7)); p.addLine(to: CGPoint(x: 12, y: 13))
        p.move(to: CGPoint(x: 12, y: 16.5)); p.addLine(to: CGPoint(x: 12, y: 17))
    }
    static let warning = Grid24 { p in
        p.move(to: CGPoint(x: 12, y: 3)); p.addLine(to: CGPoint(x: 22, y: 21)); p.addLine(to: CGPoint(x: 2, y: 21)); p.closeSubpath()
        p.move(to: CGPoint(x: 12, y: 10)); p.addLine(to: CGPoint(x: 12, y: 15))
        p.move(to: CGPoint(x: 12, y: 18)); p.addLine(to: CGPoint(x: 12, y: 18.2))
    }
    static let stopped = Grid24 { p in
        p.addEllipse(in: CGRect(x: 3, y: 3, width: 18, height: 18))
        p.addEllipse(in: CGRect(x: 10.5, y: 10.5, width: 3, height: 3))
    }
    /// One brush stroke round a circle, thinning as it closes (filled, not stroked).
    static let enso = Grid24 { p in
        var outer: [CGPoint] = [], inner: [CGPoint] = []
        for i in 0...48 {
            let f = Double(i) / 48, a = (-60 + 300 * f) * .pi / 180, w = 2.9 + (0.5 - 2.9) * pow(f, 0.8)
            outer.append(CGPoint(x: 12 + (8.4 + w / 2) * cos(a), y: 12 + (8.4 + w / 2) * sin(a)))
            inner.append(CGPoint(x: 12 + (8.4 - w / 2) * cos(a), y: 12 + (8.4 - w / 2) * sin(a)))
        }
        p.addLines(outer + inner.reversed())
        p.closeSubpath()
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

/// Progress: an ensō, the brush circle, turning once every 1.4 s; still with Reduce Motion.
private struct Enso: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false

    private var still: Bool {
        #if DEBUG
        if E2E.enabled { return true }
        #endif
        return reduceMotion
    }

    var body: some View {
        if still {
            Glyph.enso.fill(Theme.ink2)
        } else {
            Glyph.enso.fill(Theme.ink2)
                .rotationEffect(.degrees(turning ? 360 : 0))
                .animation(.linear(duration: Theme.spinDuration).repeatForever(autoreverses: false), value: turning)
                .onAppear { turning = true }
                .onDisappear { turning = false }
        }
    }
}

extension Status {
    var text: AttributedString {
        switch self {
        case .error(let s), .warning(let s), .info(let s): s
        case .working: AttributedString("Calculating…")
        case .workingForm(let label): AttributedString("Computing \(label)…")
        case .stopped(let s): AttributedString(s)
        }
    }

    var color: Color {
        switch self {
        case .error: Theme.redText
        case .warning: Theme.warn
        case .info: Theme.ink2
        case .working, .workingForm, .stopped: Theme.ink3
        }
    }
}

/// A parked control keeps its dim-free label while its button action is disabled.
private struct ParkedButtonStyle: ButtonStyle {
    var parked = true
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let opacity = configuration.isPressed ? 0.7 : (enabled || parked ? 1 : 0.5)
        configuration.label.opacity(opacity)
    }
}

#if !DEBUG
extension View {
    func e2eView(_ name: String) -> some View { self }
    func e2eFormTrack(_ line: Int) -> some View { self }
    func e2eFormSlot() -> some View { self }
    func e2eGlyphs(_ region: String, active: Bool = true) -> some View { self }
    func e2eGlyph(_ text: String, region: String? = nil, active: Bool = true) -> some View { self }
    func e2eBaseline(_ name: String, active: Bool = true) -> some View { self }
}
#endif

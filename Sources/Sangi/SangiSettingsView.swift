import SwiftUI

struct SangiSettingsView: View {
    enum Pane: String {
        case general = "General", math = "Math", copy = "Copy", appearance = "Appearance"

    }

    @Bindable var model: BarModel
    @ObservedObject var delegate: AppDelegate
    @State private var confirmClear = false

    var body: some View {
        TabView {
            paneForm(.general).tabItem { Label("General", systemImage: "gearshape") }
            paneForm(.math).tabItem { Label("Math", systemImage: "function") }
            paneForm(.copy).tabItem { Label("Copy", systemImage: "square.on.square") }
            paneForm(.appearance).tabItem { Label("Appearance", systemImage: "textformat.size") }
        }
        .background(Theme.settingsPaper)
        .alert("Clear Recent?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Recent", role: .destructive) { model.clearRecent() }
        } message: {
            let count = model.recent.count
            Text("This removes the \(count) \(count == 1 ? "line" : "lines") you kept on this Mac. It can’t be undone.")
        }
    }

    func paneForm(_ pane: Pane) -> some View {
        VStack(spacing: 12) {
            switch pane {
            case .general: general
            case .math: math
            case .copy: copy
            case .appearance: appearance
            }
        }
        .padding(20)
        .tint(Theme.accent)
        .frame(width: Theme.settingsWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.settingsPaper)
    }

    private var general: some View {
        Group {
            settingsCard {
                ShortcutRecorder(delegate: delegate).labeledContentStyle(SettingsLabelStyle())
                settingsSwitch("Launch at login", isOn: Binding(get: { delegate.loginEnabled }, set: { delegate.setLogin($0) }),
                               detail: delegate.loginError.map { Text($0).foregroundStyle(Theme.warn) })
                settingsSwitch("Show in menu bar", isOn: $delegate.showInMenuBar)
            }
            settingsCard {
                settingsRow("Bar position", detail: nil) {
                    HStack(spacing: 8) {
                        Picker("Bar position", selection: $model.barPositionMode) {
                            Text("Remember where I leave it").tag(BarPositionMode.remember)
                            Text("Always centre").tag(BarPositionMode.centre)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        Button("Reset") { model.resetBarPosition?() }
                            .accessibilityLabel("Reset Bar Position")
                    }
                }
            }
            settingsCard {
                settingsSwitch("Keep Recent", isOn: $model.keepRecent,
                               detail: Text("Lines you keep with ↩, on this Mac only").foregroundStyle(Theme.ink3))
            }
            Button("Clear Recent…") { confirmClear = true }
                .disabled(model.recent.isEmpty)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var math: some View {
        Group {
            settingsCard {
                settingsPicker("Angle unit", selection: $model.math.degrees,
                               detail: Text("Type ° (⌥⇧8) or deg after a number").foregroundStyle(Theme.ink3)) {
                    Text("Radians").tag(false)
                    Text("Degrees").tag(true)
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(model.math.decimalPlaces.formatted()).monospacedDigit().accessibilityHidden(true)
                        Stepper("Decimal places", value: $model.math.decimalPlaces, in: MathOptions.decimalRange)
                            .labelsHidden()
                            .accessibilityLabel("Decimal places")
                            .accessibilityValue(model.math.decimalPlaces.formatted())
                    }
                } label: {
                    Text("Decimal places")
                    Text("For the Decimal form; exact forms are never rounded").font(.caption).foregroundStyle(Theme.ink3)
                }
                .labeledContentStyle(SettingsLabelStyle())
            }
            settingsCard {
                settingsPicker("^ means", selection: $model.math.caretIsXOR) {
                    Text("Power").tag(false)
                    Text("XOR").tag(true)
                }
                settingsSwitch("Implicit multiplication", isOn: $model.math.implicitMultiplication,
                               detail: Text("2x means 2 × x").foregroundStyle(Theme.ink3))
            }
        }
    }

    private var copy: some View {
        settingsCard {
            settingsPicker("Exact form copies as", selection: $model.exactCopy,
                           detail: Text(model.exactCopy == .plain ? "2*sqrt(2) + 1/3" : "2√2 + ⅓")
                               .font(Theme.mono(Theme.hintSize)).foregroundStyle(Theme.ink3)) {
                ForEach(ExactCopy.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            settingsPicker("Code form language", selection: $model.codeLanguage) {
                ForEach(CodeLanguage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
    }

    private var appearance: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 6) {
                Text("Text size")
                HStack {
                    Text("A").font(.system(size: Theme.hintSize)).accessibilityHidden(true)
                    Slider(value: Binding(
                        get: { Double(BarTextSize.allCases.firstIndex(of: model.textSize) ?? 0) },
                        set: { model.textSize = BarTextSize.allCases[Int($0.rounded())] }
                    ), in: 0...3, step: 1) { Text("Text size") }
                    .labelsHidden()
                    .accessibilityValue(model.textSize.label)
                    Text("A").font(.system(size: Theme.bodySize)).accessibilityHidden(true)
                }
                HStack {
                    ForEach(BarTextSize.allCases, id: \.self) { size in
                        if size != .standard { Spacer() }
                        Text(size.label)
                    }
                }
                .font(.system(size: Theme.hintSize))
                .foregroundStyle(Theme.ink3)
                .padding(.horizontal, 18)
                .accessibilityHidden(true)
            }
            HStack(spacing: 8) {
                let scale = model.textSize.scale
                let third = MathNode.divide(.number("1"), .number("3"))
                let source = MathNode.add([.function("sqrt", [.number("8")]), third])
                let result = MathNode.add([.multiply([.number("2"), .function("sqrt", [.number("2")])]), third])
                MathView(node: source, size: Theme.inputSize * scale)
                    .foregroundStyle(Theme.ink3)
                Spacer()
                Text("=").font(Theme.math(Theme.relationSize * scale)).foregroundStyle(Theme.fnc)
                MathView(node: result, size: Theme.answerSize * scale)
                    .foregroundStyle(Theme.ink)
            }
            .frame(minHeight: 58)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Preview, square root of eight plus one third equals two square root of two plus one third")
        }
    }
}

struct FirstLaunchView: View {
    @ObservedObject var delegate: AppDelegate
    var start: (Bool) -> Void
    @State private var launchAtLogin = true
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Image(nsImage: SangiApp.icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 72, height: 72)
                    .accessibilityHidden(true)
                    .padding(.bottom, 12)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Welcome to Sangi").font(.system(size: Theme.inputSize, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text("算木").font(.system(size: Theme.bodySize, design: .serif)).foregroundStyle(Theme.ink3).accessibilityHidden(true)
                }
                Text("Press your shortcut anywhere and type. The answer appears as you type; ⌘C copies it, ↩ keeps it in Recent.")
                    .font(.system(size: Theme.buttonSize))
                    .foregroundStyle(Theme.ink3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 30)
            settingsCard {
                ShortcutRecorder(delegate: delegate).labeledContentStyle(SettingsLabelStyle())
                settingsSwitch("Launch at login", isOn: $launchAtLogin,
                               detail: delegate.loginError.map { Text($0).foregroundStyle(Theme.warn) })
                settingsSwitch("Show in menu bar", isOn: $delegate.showInMenuBar)
            }
            .padding(.horizontal, 30)
            HStack {
                Text("⌘? in the bar shows what you can type")
                    .font(.system(size: Theme.hintSize))
                    .foregroundStyle(Theme.ink3)
                    .accessibilityLabel("Command question mark in the bar shows what you can type")
                Spacer()
                Button("Start") { start(launchAtLogin) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: Theme.hit)
            }
            .padding(.horizontal, 42)
        }
        .padding(.top, 32)
        .padding(.bottom, 24)
        .frame(width: Theme.welcomeWidth)
        .foregroundStyle(Theme.ink)
        .tint(Theme.accent)
        .background {
            ZStack {
                Theme.settingsPaper
                if contrast != .increased {
                    Paper.grain.renderingMode(.template).resizable(resizingMode: .tile).foregroundStyle(Theme.grainInk)
                }
            }
            .ignoresSafeArea()
        }
    }
}


@MainActor private func settingsSwitch(_ title: String, isOn: Binding<Bool>, detail: Text? = nil) -> some View {
    settingsRow(title, detail: detail) {
        Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch)
    }
}

private func settingsPicker<Value: Hashable, Options: View>(_ title: String, selection: Binding<Value>,
                                                             detail: Text? = nil, @ViewBuilder options: () -> Options) -> some View {
    settingsRow(title, detail: detail) {
        Picker(title, selection: selection, content: options).labelsHidden().pickerStyle(.menu)
    }
}

private func settingsRow<Content: View>(_ title: String, detail: Text?, @ViewBuilder content: () -> Content) -> some View {
    LabeledContent(content: content) {
        Text(title)
        if let detail { detail.font(.caption) }
    }
    .labeledContentStyle(SettingsLabelStyle())
}

private struct SettingsLabelStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) { configuration.label }
            Spacer(minLength: 0)
            configuration.content
        }
    }
}

private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    Group(subviews: content()) { rows in
        VStack(spacing: 0) {
            ForEach(rows) { row in
                if row.id != rows.first?.id {
                    Rectangle().fill(Theme.line).frame(height: Theme.hairline).accessibilityHidden(true)
                }
                row.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 14)
        .background(Theme.settingsCard, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: Theme.hairline))
    }
}

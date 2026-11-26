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
        Form {
            switch pane {
            case .general: general
            case .math: math
            case .copy: copy
            case .appearance: appearance
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .tint(Theme.accent)
        .frame(width: Theme.settingsWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.settingsPaper)
    }

    private var general: some View {
        Group {
            Section {
                ShortcutRecorder(delegate: delegate)
                Toggle(isOn: Binding(get: { delegate.loginEnabled }, set: { delegate.setLogin($0) })) {
                    Text("Launch at login")
                    if let error = delegate.loginError { Text(error).foregroundStyle(Theme.warn) }
                }
                .toggleStyle(.switch)
                Toggle("Show in menu bar", isOn: $delegate.showInMenuBar).toggleStyle(.switch)
            }
            Section {
                Toggle(isOn: $model.keepRecent) {
                    Text("Keep Recent")
                    Text("Lines you keep with ↩, on this Mac only")
                }
                .toggleStyle(.switch)
            } footer: {
                Button("Clear Recent…") { confirmClear = true }
                    .disabled(model.recent.isEmpty)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var math: some View {
        Group {
            Section {
                Picker(selection: $model.math.degrees) {
                    Text("Radians").tag(false)
                    Text("Degrees").tag(true)
                } label: {
                    Text("Angle unit")
                    Text("Type ° (⌥⇧8) or deg after a number")
                }
                .pickerStyle(.menu)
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
                    Text("For the Decimal form; exact forms are never rounded")
                }
            }
            Section {
                Picker("^ means", selection: $model.math.caretIsXOR) {
                    Text("Power").tag(false)
                    Text("XOR").tag(true)
                }
                .pickerStyle(.menu)
                Toggle(isOn: $model.math.implicitMultiplication) {
                    Text("Implicit multiplication")
                    Text("2x means 2 × x")
                }
                .toggleStyle(.switch)
            }
        }
    }

    private var copy: some View {
        Section {
            Picker(selection: $model.exactCopy) {
                ForEach(ExactCopy.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            } label: {
                Text("Exact form copies as")
                Text(model.exactCopy == .plain ? "2*sqrt(2) + 1/3" : "2√2 + ⅓")
                    .font(Theme.mono(Theme.hintSize))
            }
            .pickerStyle(.menu)
            Picker("Code form language", selection: $model.codeLanguage) {
                ForEach(CodeLanguage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
        }
    }

    private var appearance: some View {
        Section {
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
                Image(systemName: "equal")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 72)
                    .background(Theme.seal, in: .rect(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.8), lineWidth: 2).padding(6))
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
            Form {
                Section {
                    ShortcutRecorder(delegate: delegate)
                    Toggle(isOn: $launchAtLogin) {
                        Text("Launch at login")
                        if let error = delegate.loginError { Text(error).foregroundStyle(Theme.warn) }
                    }
                    .toggleStyle(.switch)
                    Toggle("Show in menu bar", isOn: $delegate.showInMenuBar).toggleStyle(.switch)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, -30) // The grouped Form adds a bottom inset before the footer.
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

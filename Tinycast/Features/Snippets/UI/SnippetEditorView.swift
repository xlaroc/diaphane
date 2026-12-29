import SwiftUI

struct SnippetEditorView: View {
    @Bindable var editor: SnippetEditorSession
    let openMenuCorner: MenuPanelCorner?
    let openInputMenu: (PopoverMenuContent, MenuPanelCorner, Int) -> Void

    @Environment(SnippetCoordinator.self) private var coordinator
    @Environment(PaletteState.self) private var palette
    @Environment(\.metrics) private var metrics
    @State private var focusedField: SnippetEditorSession.Field?
    @FocusState private var focusedControl: SnippetEditorSession.Field?
    @State private var placeholderMenuFrame: CGRect = .zero

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: metrics.spacing.lg) {
                    header
                    templateEditor
                    preview
                }
                .padding(.horizontal, metrics.spacing.xl)
                .padding(.top, metrics.spacing.xl)
            }
            footer
        }
        .disabled(editor.isSaving)
        .focusEffectDisabled()
        .task(id: palette.focusToken) {
            palette.noteEditingField(true)
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedField = editor.focusedField
        }
        .task(id: editor.isSaving) {
            if editor.isSaving { await coordinator.saveSnippet(editor) }
        }
        .onChange(of: editor.focusedField) { _, field in focusedField = field }
        .onChange(of: focusedField) { _, field in
            if let field { editor.focusedField = field }
            focusedControl = field == .enabled || field == .confirmation ? field : nil
        }
        .onChange(of: focusedControl) { _, field in
            if let field { focusedField = field }
        }
        .onDisappear {
            coordinator.editorDidClose(editor)
            palette.noteEditingField(false)
        }
    }

    private var header: some View {
        HStack(spacing: metrics.spacing.md) {
            FormTextInput(
                text: $editor.name, focused: focusBinding(.name),
                placeholder: String(localized: "Untitled snippet"),
                label: String(localized: "Snippet name"), moveFocus: editor.advanceFocus,
                font: .systemFont(
                    ofSize: metrics.typography.textNSFont(.body).pointSize * 1.6, weight: .semibold)
            )
            .frame(height: metrics.size.dialogButtonHeight)
            .accessibilityHint("Required. Shown in the library and launcher.")
            FormTextInput(
                text: $editor.keyword, focused: focusBinding(.keyword),
                placeholder: String(localized: "!keyword"),
                label: String(localized: "Snippet keyword"), moveFocus: editor.advanceFocus
            )
            .frame(width: metrics.size.textAreaUnit * 3, height: metrics.size.dialogButtonHeight)
            .background(Theme.Colors.cardFill, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(focusedField == .keyword ? Color.accentColor : .clear)
                    .allowsHitTesting(false)
            }
            .accessibilityHint("Optional. Type this to expand the snippet.")
        }
    }

    private var templateEditor: some View {
        VStack(alignment: .leading, spacing: metrics.spacing.md) {
            FormTextArea(
                text: $editor.text, selection: $editor.selection, focused: focusBinding(.template),
                minimumHeight: metrics.size.textAreaUnit * 5,
                label: String(localized: "Snippet template"), moveFocus: editor.advanceFocus
            )
            .accessibilityHint("Enter the text diaphane expands.")
            HStack(spacing: metrics.spacing.md) {
                chip(String(localized: "Clipboard"), token: "{clipboard}")
                chip(String(localized: "Date"), token: "{date}")
                chip(String(localized: "Argument"), token: "{argument name=\"Name\"}")
                Spacer()
                placeholderMenu
            }
            .padding(.horizontal, metrics.spacing.xl)
            .font(metrics.typography.rowTrailing)
            .foregroundStyle(Theme.Colors.textSecondary)
        }
    }

    private func chip(_ title: String, token: String) -> some View {
        Button {
            editor.insert(token)
            focusedField = .template
        } label: {
            Label(title, systemImage: "plus")
                .padding(.horizontal, metrics.spacing.md)
                .padding(.vertical, metrics.spacing.xs)
                .background(Theme.Colors.cardFill, in: RoundedRectangle(cornerRadius: metrics.spacing.sm))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: metrics.spacing.xs) {
            Text("Preview")
                .font(metrics.typography.sectionHeader)
                .foregroundStyle(Theme.Colors.textSecondary)
            Text(editor.text.isEmpty ? String(localized: "Your expanded text shows here.") : previewText)
                .font(metrics.typography.rowTrailing)
                .foregroundStyle(Theme.Colors.textPrimary)
                .lineLimit(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, metrics.spacing.md)
        .overlay(alignment: .leading) {
            Capsule().fill(Color.accentColor).frame(width: 2)
        }
        .padding(.horizontal, metrics.spacing.xl)
    }

    // Sample values only, so the preview never shows what is really on the clipboard.
    private var previewText: String {
        let context = SnippetTemplateEngine.ExpansionContext(
            clipboardHistory: [String(localized: "‹clipboard›")],
            selection: String(localized: "‹selection›"),
            now: Date(), calendar: .current, locale: .current, timeZone: .current,
            makeUUID: { "00000000-0000-0000-0000-000000000000" })
        return SnippetTemplateEngine.expand(text: editor.text, context: context).text
    }

    private var placeholderMenuCorner: MenuPanelCorner {
        .belowControl(placeholderMenuFrame, trailing: false)
    }

    private var placeholderMenu: some View {
        PlaceholderMenuButton(
            isOpen: openMenuCorner == placeholderMenuCorner, frame: $placeholderMenuFrame,
            action: showPlaceholderMenu)
    }

    private func showPlaceholderMenu() {
        let insertionSelection = editor.selection
        let groups: [(title: String, tokens: [String])] = [
            (String(localized: "Text"), ["{cursor}", "{clipboard}", "{selection}", "{uuid}"]),
            (String(localized: "Date & Time"), ["{date}", "{time}", "{datetime}", "{day}"]),
            (String(localized: "Arguments"), ["{argument name=\"Name\"}"]),
            (String(localized: "Snippets"), ["{snippet name=\"Name\"}"])
        ]
        let items = groups.flatMap { group in
            group.tokens.enumerated().map { index, token in
                PopoverMenuItem(
                    title: token, icon: .blank, sectionTitle: index == 0 ? group.title : nil,
                    startsSection: index == 0
                ) {
                    editor.selection = insertionSelection
                    editor.insert(token)
                    focusedField = .template
                }
            }
        }
        openInputMenu(PopoverMenuContent(items: items), placeholderMenuCorner, 0)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: metrics.spacing.sm) {
            if let errorMessage = editor.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: metrics.spacing.xl) {
                option(
                    String(localized: "Enabled"),
                    detail: String(localized: "Disabled snippets cannot be expanded."),
                    value: $editor.isEnabled, focus: .enabled)
                option(
                    String(localized: "Show confirmation"),
                    detail: String(localized: "Confirm on screen after this snippet is inserted."),
                    value: $editor.showsConfirmation, focus: .confirmation)
                Spacer()
                Button("Cancel  esc") { coordinator.cancelSnippetEditing() }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.Colors.textSecondary)
                Button(editor.isSaving ? "Saving…" : "Save  ⌘S") { coordinator.requestSnippetSave() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!editor.canSave)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .font(metrics.typography.rowTrailing)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(.horizontal, metrics.spacing.xl * 2)
        .padding(.vertical, metrics.spacing.lg)
    }

    private func focusBinding(_ field: SnippetEditorSession.Field) -> Binding<Bool> {
        Binding(
            get: { focusedField == field },
            set: { value in
                if value { focusedField = field } else if focusedField == field { focusedField = nil }
            })
    }

    private func option(
        _ title: String, detail: String, value: Binding<Bool>, focus: SnippetEditorSession.Field
    ) -> some View {
        Toggle(title, isOn: value)
        .help(detail)
        .accessibilityHint(detail)
        .focusable()
        .focused($focusedControl, equals: focus)
        .onKeyPress(.space) {
            value.wrappedValue.toggle()
            return .handled
        }
    }
}

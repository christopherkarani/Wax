#if canImport(SwiftUI)
import SwiftUI
import Wax

/// A screen where a person reads, fixes and deletes what an app remembers about them.
///
/// Tapping a memory or fact edits it, and swiping it left deletes it. Push it onto a
/// navigation stack or show it in a sheet:
///
/// ```swift
/// .sheet(isPresented: $showsMemories) {
///     NavigationStack { MemoryScreen(memory) }
/// }
/// ```
///
/// Pass ``Wax/Memory/user(_:)`` to show one person's memories in an app that several people
/// use. The texts are looked up in the app's own string catalog, so an app can translate them.
public struct MemoryScreen: View {
    @State private var model: MemoryScreenModel
    @State private var editing: MemoryScreenModel.Item?
    @State private var confirmsForgettingEverything = false

    public init(_ memory: Memory) {
        _model = State(initialValue: MemoryScreenModel(memory: memory))
    }

    public var body: some View {
        List {
            if !model.facts.isEmpty {
                Section("Facts") { rows(model.facts) }
            }
            if !model.entries.isEmpty {
                Section {
                    rows(model.entries)
                    if model.hasMoreEntries {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .id(model.entries.last?.id)
                            .task { await model.loadMoreEntries() }
                    }
                } header: {
                    // On its own, the list is already named by the screen's title.
                    if !model.facts.isEmpty { Text("Memories") }
                }
            }
            if !model.isEmpty {
                Section {
                    Button("Delete Everything", role: .destructive) { confirmsForgettingEverything = true }
                        .confirmationDialog(
                            "Delete everything that is remembered?",
                            isPresented: $confirmsForgettingEverything,
                            titleVisibility: .visible
                        ) {
                            Button("Delete Everything", role: .destructive) {
                                Task { await model.forgetEverything() }
                            }
                        } message: {
                            Text("This can't be undone.")
                        }
                }
            }
        }
        .overlay {
            if !model.hasLoaded, model.errorMessage == nil {
                ProgressView()
            } else if model.hasLoaded, model.isEmpty {
                ContentUnavailableView(
                    "Nothing Remembered",
                    systemImage: "tray",
                    description: Text("What this app remembers about you appears here.")
                )
            }
        }
        .navigationTitle("Memories")
        .task { await model.reload() }
        .refreshable { await model.reload() }
        .sheet(item: $editing) { item in
            MemoryEditor(item: item, model: model)
        }
        // While the editor is open it shows the alert itself.
        .memoryErrorAlert(model, isActive: editing == nil)
    }

    private func rows(_ items: [MemoryScreenModel.Item]) -> some View {
        ForEach(items) { item in
            Button {
                editing = item
            } label: {
                MemoryRow(item: item)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edits this memory")
            .swipeActions(edge: .trailing) {
                deleteButton(item)
            }
            .contextMenu {
                Button("Edit", systemImage: "pencil") { editing = item }
                deleteButton(item)
            }
        }
    }

    private func deleteButton(_ item: MemoryScreenModel.Item) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            Task { await model.forget(item) }
        }
    }
}

private struct MemoryRow: View {
    let item: MemoryScreenModel.Item
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: item.text)
                .lineLimit(5)
            // Side by side, large text would wrap into two narrow columns.
            let isLargeText = dynamicTypeSize.isAccessibilitySize
            let layout = isLargeText
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 6))
            layout {
                if let topic = item.topic {
                    Text(verbatim: topic)
                    if !isLargeText { Text(verbatim: "·").accessibilityHidden(true) }
                }
                Text(item.date, format: .dateTime.day().month().year())
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }
}

private struct MemoryEditor: View {
    let item: MemoryScreenModel.Item
    let model: MemoryScreenModel
    @State private var text: String
    @State private var isSaving = false
    @FocusState private var isEditingText: Bool
    @Environment(\.dismiss) private var dismiss

    init(item: MemoryScreenModel.Item, model: MemoryScreenModel) {
        self.item = item
        self.model = model
        _text = State(initialValue: item.text)
    }

    private var canSave: Bool {
        !isSaving && text != item.text && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Memory", text: $text, axis: .vertical)
                    .labelsHidden()
                    .focused($isEditingText)
                    .onAppear { isEditingText = true }
            }
            .navigationTitle("Edit Memory")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!canSave)
                }
            }
            .memoryErrorAlert(model, isActive: true)
        }
        .interactiveDismissDisabled(isSaving)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 200)
        #endif
    }

    private func save() {
        isSaving = true
        Task {
            let saved = await model.correct(item, to: text)
            isSaving = false
            if saved { dismiss() }
        }
    }
}

extension View {
    fileprivate func memoryErrorAlert(_ model: MemoryScreenModel, isActive: Bool) -> some View {
        alert(
            "Something Went Wrong",
            isPresented: Binding(
                get: { isActive && model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: model.errorMessage ?? "")
        }
    }
}
#endif

import MumboCore
import SwiftUI

/// Searchable modal picker for installed sandbox-safe Audio Unit / AUv3 effects
/// with automatic built-in categories, custom category overrides, and grouping controls.
public struct AudioPluginPickerSheet: View {
    private enum GroupingMode: String, CaseIterable {
        case category = "Category"
        case manufacturer = "Manufacturer"
    }

    @ObservedObject var rackManager: AudioPluginRackManager
    public let trackKey: String
    public let onSelect: (MumboDiscoveredPlugin) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""
    @State private var selectedCategory: String? = nil
    @State private var groupingMode: GroupingMode = .category
    @State private var customCategoryPlugin: MumboDiscoveredPlugin?
    @State private var customCategoryInput: String = ""

    public init(
        rackManager: AudioPluginRackManager,
        trackKey: String,
        onSelect: @escaping (MumboDiscoveredPlugin) -> Void
    ) {
        self.rackManager = rackManager
        self.trackKey = trackKey
        self.onSelect = onSelect
    }

    private var availableFilterCategories: [String] {
        let present = Set(rackManager.discoveredPlugins.map { rackManager.category(for: $0) })
        return rackManager.availableCategories.filter { present.contains($0) }
    }

    private var filteredPlugins: [MumboDiscoveredPlugin] {
        let base = rackManager.discoveredPlugins(in: selectedCategory)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.manufacturer.localizedCaseInsensitiveContains(query)
                || $0.typeLabel.localizedCaseInsensitiveContains(query)
                || rackManager.category(for: $0).localizedCaseInsensitiveContains(query)
        }
    }

    private var groupedPlugins: [(title: String, plugins: [MumboDiscoveredPlugin])] {
        switch groupingMode {
        case .category:
            let order = Dictionary(uniqueKeysWithValues: rackManager.availableCategories.enumerated().map { ($1, $0) })
            return Dictionary(grouping: filteredPlugins, by: { rackManager.category(for: $0) })
                .map { (title: $0.key, plugins: $0.value) }
                .sorted { lhs, rhs in
                    let li = order[lhs.title] ?? Int.max
                    let ri = order[rhs.title] ?? Int.max
                    if li != ri { return li < ri }
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
        case .manufacturer:
            return Dictionary(grouping: filteredPlugins, by: \.manufacturer)
                .map { (title: $0.key, plugins: $0.value) }
                .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                categoryFilterBar
                Divider()
                List {
                    if groupedPlugins.isEmpty {
                        ContentUnavailableView(
                            "No Audio Units Found",
                            systemImage: "waveform.path.ecg",
                            description: Text("No sandbox-safe AU/AUv3 effects matched your filter.")
                        )
                    } else {
                        ForEach(groupedPlugins, id: \.title) { group in
                            Section(group.title) {
                                ForEach(group.plugins) { plugin in
                                    pluginRow(plugin)
                                }
                            }
                        }
                    }
                }
                .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: !groupedPlugins.isEmpty)
            }
            .searchable(text: $searchText, prompt: "Search Audio Units")
            .navigationTitle("Add Audio Unit")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 8) {
                        Picker("Group", selection: $groupingMode) {
                            ForEach(GroupingMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()

                        Button {
                            rackManager.discoverPlugins()
                        } label: {
                            Label("Rescan", systemImage: "arrow.clockwise")
                        }
                    }
                }
            }
            .alert(
                "Custom Category",
                isPresented: Binding(
                    get: { customCategoryPlugin != nil },
                    set: { if !$0 { customCategoryPlugin = nil } }
                ),
                presenting: customCategoryPlugin
            ) { plugin in
                TextField("Category Name", text: $customCategoryInput)
                Button("Save") {
                    rackManager.setCategoryOverride(customCategoryInput, for: plugin.id)
                    customCategoryInput = ""
                    customCategoryPlugin = nil
                }
                Button("Cancel", role: .cancel) {
                    customCategoryInput = ""
                    customCategoryPlugin = nil
                }
            } message: { plugin in
                Text("Assign a custom category for \"\(plugin.name)\".")
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 460)
        #endif
        .onAppear {
            if rackManager.discoveredPlugins.isEmpty {
                rackManager.discoverPlugins()
            }
        }
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                categoryChip(title: "All", value: nil)
                ForEach(availableFilterCategories, id: \.self) { category in
                    categoryChip(title: category, value: category)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .mumboScrollEdgeEffect(edges: [.leading, .trailing], style: .soft)
        .background(.ultraThinMaterial)
    }

    private func categoryChip(title: String, value: String?) -> some View {
        let isSelected = selectedCategory == value
        return Button {
            selectedCategory = value
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(isSelected ? Color.accentColor : Color.primary.opacity(0.08))
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func pluginRow(_ plugin: MumboDiscoveredPlugin) -> some View {
        let resolvedCategory = rackManager.category(for: plugin)
        let isCustom = rackManager.isCustomCategory(for: plugin.id)

        return HStack(spacing: 8) {
            Button {
                InteractionFeedback.action()
                onSelect(plugin)
                dismiss()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(plugin.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            if isCustom {
                                Text("Custom")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            }
                        }
                        Text("\(plugin.manufacturer) · \(groupingMode == .category ? plugin.typeLabel : resolvedCategory)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "plus.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                categoryMenuContent(for: plugin)
            } label: {
                Image(systemName: "tag")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
            .help("Assign category")
        }
        .contextMenu {
            Menu("Category") {
                categoryMenuContent(for: plugin)
            }
        }
    }

    @ViewBuilder
    private func categoryMenuContent(for plugin: MumboDiscoveredPlugin) -> some View {
        let current = rackManager.category(for: plugin)
        ForEach(rackManager.availableCategories, id: \.self) { category in
            Button {
                rackManager.setCategoryOverride(category, for: plugin.id)
            } label: {
                Label(category, systemImage: current == category ? "checkmark" : "tag")
            }
        }
        Divider()
        Button {
            customCategoryInput = current
            customCategoryPlugin = plugin
        } label: {
            Label("Custom Category…", systemImage: "plus")
        }
        if rackManager.isCustomCategory(for: plugin.id) {
            Button(role: .destructive) {
                rackManager.setCategoryOverride(nil, for: plugin.id)
            } label: {
                Label("Reset to Auto", systemImage: "arrow.counterclockwise")
            }
        }
    }
}

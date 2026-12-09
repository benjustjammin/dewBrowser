import SwiftUI

struct TabGridView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismissSheet
    /// When shown as a tab (iPhone Duo): called instead of dismissing, and there's no Done button.
    var onFinish: (() -> Void)?

    private func dismiss() {
        if let onFinish { onFinish() } else { dismissSheet() }
    }

    var body: some View {
        let space = store.currentSpace
        let groups = store.groups(in: store.selectedSpaceID)
        let grouped = Set(groups.flatMap(\.tabIDs))
        let loose = store.orderedTabs.filter { !grouped.contains($0.id) }
        NavigationStack {
            ScrollView {
                if !loose.isEmpty || groups.isEmpty {
                    deck(loose, tint: space.color)
                }
                // Each group: its name (tap to fold it away), ⋯ for the rest, and its own deck of tabs.
                ForEach(groups) { group in
                    GroupHeader(group: group)
                    if !group.isCollapsed {
                        deck(store.orderedTabs.filter { group.tabIDs.contains($0.id) }, tint: space.color)
                    }
                }
                if !store.cloudSync.remoteDevices.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("From Your Other Devices").font(.headline).padding(.horizontal, 8)
                        RemoteTabsView(onOpen: { dismiss() })
                    }
                    .padding(12)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                }
            }
            .safeAreaInset(edge: .top) { SpaceChips() }
            .alert("Rename Group", isPresented: Binding(get: { store.editingGroupID != nil }, set: { if !$0 { store.editingGroupID = nil } })) {
                if let id = store.editingGroupID, let group = store.groups.first(where: { $0.id == id }) {
                    TextField("Group name", text: Binding(get: { group.name }, set: { name in store.updateGroup(id) { $0.name = name } }))
                }
                Button("Done") { store.editingGroupID = nil }
            }
            .background(space.color.opacity(0.08))
            .navigationTitle(space.name)
            .navigationBarTitleDisplayMode(.inline)
            // Primary actions: on iPhone Duo iOS puts these in the right-edge column; ✓ sits beside +.
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("New Tab", systemImage: "plus") {
                        dismiss()
                        store.showCommandBar(newTab: true)
                    }
                    if onFinish == nil {
                        Button("Done", systemImage: "checkmark") { dismiss() }
                    }
                }
            }
        }
        .tint(store.isPrivate ? Color.white : space.color)  // private's grey accent would look disabled
    }

    /// A deck of tabs: tap one to switch to it, long-press for more (groups included).
    private func deck(_ tabs: [BrowserTab], tint: Color) -> some View {
        TabDeck(tabs: tabs, tint: tint) { tab in
            store.select(tab)
            dismiss()
        } menu: { tab in
            Group {
                if let url = tab.url, !tab.isInternalPage {
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                }
                Button(tab.isPinned ? "Unpin" : "Pin", systemImage: tab.isPinned ? "pin.slash" : "pin") { store.togglePin(tab) }
                if tab.url != nil, !tab.isInternalPage, !store.isPrivate {
                    let bookmarked = store.isBookmarked(tab)
                    Button(bookmarked ? "Remove Bookmark" : "Bookmark", systemImage: bookmarked ? "star.slash" : "star") {
                        store.toggleBookmark(for: tab)
                    }
                }
                Button("Duplicate", systemImage: "plus.square.on.square") { store.duplicate(tab) }
                let others = store.spaces.filter { $0.id != tab.spaceID }
                if !others.isEmpty {
                    Menu("Open in Space") {
                        ForEach(others) { other in Button(other.name) { store.open(tab, inSpace: other.id) } }
                    }
                }
                TabGroupMenuItems(tab: tab)
                Button("Close", systemImage: "xmark", role: .destructive) { store.close(tab) }
            }
        }
    }
}

/// A group's heading in the tab overview: tap to fold it away or open it out; ⋯ to rename, add a tab, ungroup or close.
private struct GroupHeader: View {
    @Environment(BrowserStore.self) private var store
    let group: TabGroup

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.stack.fill").font(.subheadline).foregroundStyle(.secondary)
            Text(group.name.isEmpty ? "Group" : group.name).font(.headline).lineLimit(1)
            Text("\(group.tabIDs.count)").font(.subheadline).foregroundStyle(.secondary)
            Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .rotationEffect(.degrees(group.isCollapsed ? -90 : 0))
            Spacer()
            Menu { GroupMenu(group: group) } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 40, height: 36)
            }
        }
        .padding(.leading, 20).padding(.trailing, 10)
        .padding(.top, 6)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.snappy(duration: 0.2)) { store.updateGroup(group.id) { $0.isCollapsed.toggle() } } }
    }
}

private struct SpaceChips: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.spaces) { space in
                    let selected = space.id == store.currentSpace.id
                    HStack(spacing: 6) {
                        SpaceBadge(space: space, size: 20)
                        Text(space.name).font(.subheadline.weight(.semibold))
                        Text("\(store.orderedTabs(in: space.id).count)").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(selected ? space.color.opacity(0.22) : Color.secondary.opacity(0.1), in: Capsule())
                    .onTapGesture { withAnimation(.snappy) { store.selectSpace(space.id) } }
                    .onLongPressGesture { store.beginEditing(space) }
                }
                if store.hasPrivateTabs || store.isPrivate {
                    HStack(spacing: 6) {
                        Image(systemName: "eye.slash").font(.caption.weight(.semibold))
                        Text("Private").font(.subheadline.weight(.semibold))
                        Text("\(store.orderedTabs(in: BrowserStore.privateSpaceID).count)").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(store.isPrivate ? Color.gray.opacity(0.35) : Color.secondary.opacity(0.1), in: Capsule())
                    .onTapGesture { withAnimation(.snappy) { store.selectSpace(BrowserStore.privateSpaceID) } }
                }
                Button { store.beginNewSpace() } label: {
                    Image(systemName: "plus").frame(width: 34, height: 34).background(Color.secondary.opacity(0.1), in: Circle())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .background(.bar)
        .sheet(item: Bindable(store).spaceEditor) { SpaceEditorView(state: $0).presentationDetents([.large]) }
    }
}

private struct TabCard: View {
    @Environment(BrowserStore.self) private var store
    let tab: BrowserTab
    let isSelected: Bool
    let tint: Color
    /// The title bar and the picture.
    static let height: CGFloat = 32 + 180

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                FaviconView(url: tab.faviconURL, size: 14)
                Text(tab.displayTitle).font(.caption.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                if tab.isPinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                Button { withAnimation { store.close(tab) } } label: {
                    Image(systemName: "xmark").font(.caption2.bold()).frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(height: 32)
            // A fixed-size box with the thumbnail laid over it, so a wide screenshot can't stretch the card.
            Color(uiColor: .secondarySystemBackground)
                .frame(maxWidth: .infinity)
                .frame(height: 180)
                .overlay(alignment: .top) {
                    if let thumbnail = tab.thumbnail {
                        Image(uiImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        FaviconView(url: tab.faviconURL, size: 36).frame(maxHeight: .infinity)
                    }
                }
                .clipped()
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(isSelected ? tint : .clear, lineWidth: 2.5))
        // The shadow comes from the card's shape, not its contents: far cheaper to draw while the deck scrolls.
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: .systemBackground))
            .shadow(color: .black.opacity(0.16), radius: 12, x: -2, y: 4))
    }
}

/// Flick a card up to close its tab, like the iPhone's app switcher. Each card is a little vertical scroll view of
/// its own rather than carrying a drag gesture: the system then tells an upward flick from a sideways scroll itself,
/// and the deck's sideways scrolling stays as smooth as any other (a drag gesture on every card made it heavy).
private struct FlickUpToClose: ViewModifier {
    let height: CGFloat
    let close: () -> Void
    @State private var lifted: CGFloat = 0
    @State private var closing = false

    func body(content: Content) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            content
                .frame(height: height)
                .offset(y: closing ? -800 : 0)
                .opacity(closing ? 0 : 1 - min(Double(lifted) / 300, 0.6))
        }
        .frame(height: height)
        .scrollBounceBehavior(.always, axes: .vertical)   // the card can be pulled up, then springs back
        .scrollClipDisabled()
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in
            lifted = max(y, 0)
        }
        .onScrollPhaseChange { old, new, context in
            guard old == .interacting, new != .interacting, !closing else { return }
            let flung = (context.velocity?.dy ?? 0) > 900   // points a second, upward
            guard lifted > 70 || flung else { return }
            withAnimation(.easeIn(duration: 0.18)) { closing = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { close() }
        }
    }
}

/// Tabs as an overlapping deck of cards (current tab on top), scrolling sideways. It settles with a card in the
/// middle (never half off the edge), opens on the current tab, and cards ease slightly smaller away from the middle.
/// Only the cards on screen are drawn. Tap a card to switch to it; long-press for more.
private struct TabDeck<Menu: View>: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    let tabs: [BrowserTab]
    let tint: Color
    let open: (BrowserTab) -> Void
    @ViewBuilder let menu: (BrowserTab) -> Menu
    @State private var centred: BrowserTab.ID?

    var body: some View {
        let current = tabs.firstIndex { store.isSelected($0) }
        let selectedIndex = current ?? 0
        let cardWidth: CGFloat = sizeClass == .regular ? 300 : 220
        // Each card covers the previous one by a quarter of its width.
        let overlap = cardWidth * 0.25
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: -overlap) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                    TabCard(tab: tab, isSelected: index == current, tint: tint)
                        .frame(width: cardWidth)
                        .scrollTransition(.interactive, axis: .horizontal) { card, phase in
                            card.scaleEffect(1 - min(abs(phase.value), 1) * 0.06)
                        }
                        .modifier(FlickUpToClose(height: TabCard.height) { withAnimation(.snappy) { store.close(tab) } })
                        .zIndex(Double(tabs.count - abs(index - selectedIndex)))
                        .onTapGesture { open(tab) }
                        .contextMenu { menu(tab) }
                        .id(tab.id)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 18)
            .animation(.snappy, value: tabs.map(\.id))
        }
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
        .scrollPosition(id: $centred, anchor: .center)
        .onAppear { if tabs.indices.contains(selectedIndex) { centred = tabs[selectedIndex].id } }
    }
}

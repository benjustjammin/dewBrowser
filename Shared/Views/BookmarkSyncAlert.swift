import SwiftUI

/// Asks before iCloud removes many bookmarks at once (BrowserStore.bookmarkSyncQuestion).
struct BookmarkSyncAlert: ViewModifier {
    @Environment(BrowserStore.self) private var store

    func body(content: Content) -> some View {
        let question = store.bookmarkSyncQuestion
        content.alert(question?.title ?? "", isPresented: Binding(get: { store.bookmarkSyncQuestion != nil }, set: { _ in })) {
            Button(question?.goneElsewhere.isEmpty == false ? "Keep Them" : "Bring Them Back", role: .cancel) {
                store.answerBookmarkSync(remove: false)
            }
            Button("Remove", role: .destructive) { store.answerBookmarkSync(remove: true) }
        } message: {
            Text(question?.message ?? "")
        }
    }
}

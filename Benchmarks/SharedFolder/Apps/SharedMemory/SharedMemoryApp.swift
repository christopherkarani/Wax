import SwiftUI

/// Built twice, as Travel and as Recipes: two apps with a bundle ID, a sandbox and a store each.
@main
struct SharedMemoryApp: App {
    @State private var model = MemoryModel()

    var body: some Scene {
        WindowGroup {
            MemoryView(model: model)
        }
    }
}

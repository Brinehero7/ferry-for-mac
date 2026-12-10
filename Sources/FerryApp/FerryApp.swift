import SwiftUI
import FerryCore

@main
struct FerryApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup(Brand.name) {
            ContentView().environmentObject(model).frame(minWidth: 980, minHeight: 600)
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Rescan Games") { model.games = [:]; model.refresh() }.keyboardShortcut("r")
            }
        }
        Settings { AppSettings().environmentObject(model) }
    }
}

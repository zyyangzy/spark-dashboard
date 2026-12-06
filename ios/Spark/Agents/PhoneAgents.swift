import SwiftUI

struct PhoneAgents: View {
    var body: some View {
        ContentUnavailableView("Agents", systemImage: "bubble.left.and.text.bubble.right", description: Text("Coming soon"))
            .pageBackground()
            .navigationTitle("Agents")
    }
}

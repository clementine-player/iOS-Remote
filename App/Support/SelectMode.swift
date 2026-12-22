import SwiftUI

extension View {
    /// Hides the tab bar and the mini player while [isSelecting], for a screen with a bar of its
    /// own at the bottom in select mode: they'd cover it.
    func hidesTabBar(whileSelecting isSelecting: Bool) -> some View {
        modifier(SelectModeBars(isSelecting: isSelecting))
    }

    /// The accessory above the tab bar, while [isEnabled]. iOS 26.0 can't take it away, so there
    /// it always shows.
    @ViewBuilder
    func bottomAccessory(isEnabled: Bool, @ViewBuilder content: () -> some View) -> some View {
        if #available(iOS 26.1, *) {
            tabViewBottomAccessory(isEnabled: isEnabled, content: content)
        } else {
            tabViewBottomAccessory(content: content)
        }
    }
}

private struct SelectModeBars: ViewModifier {
    let isSelecting: Bool

    @Environment(AppModel.self) private var model
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .toolbarVisibility(isSelecting ? .hidden : .automatic, for: .tabBar)
            .onChange(of: isSelecting) { update(isSelecting) }
            // A screen can go while selecting, such as when Clementine disconnects, and come back.
            .onAppear { update(isSelecting) }
            .onDisappear { update(false) }
    }

    /// Hiding the tab bar leaves the mini player, which belongs to the tabs (MainView).
    private func update(_ isSelecting: Bool) {
        if isSelecting {
            model.selectingScreen = id
        } else if model.selectingScreen == id {
            model.selectingScreen = nil
        }
    }
}

/// How many are selected, at the start of select mode's bar.
struct SelectedCount: View {
    let count: Int

    var body: some View {
        Text("\(count) selected")
            .textStyle(.bodyMedium)
            // iOS 26 cuts it short otherwise.
            .fixedSize()
            .padding(.horizontal, Metrics.space2)
    }
}

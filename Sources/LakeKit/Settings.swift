import Foundation
import SwiftUI

public struct SettingsView<Content>: View where Content: View {
    let tabItems: Content
    
    public var body: some View {
        TabView {
            tabItems
        }
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 560, minHeight: 380, idealHeight: 460)
    }
    
    public init(@ViewBuilder tabItems: () -> Content) {
        self.tabItems = tabItems()
    }
        
}

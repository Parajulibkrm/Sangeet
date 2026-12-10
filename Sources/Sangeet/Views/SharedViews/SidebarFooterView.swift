import SwiftUI

struct SidebarFooterView: View {
    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.3)
            SidebarProfileView()
        }
    }
}

import SwiftUI

struct WatchMainView: View {
    @EnvironmentObject var model: WatchModel

    var body: some View {
        DaysWatchView(preview: model.preview, days: model.days)
        .onAppear {
            model.setup()
        }
    }
}

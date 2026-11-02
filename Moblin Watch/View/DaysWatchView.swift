import SwiftUI

struct DaysWatchView: View {
    @EnvironmentObject var model: WatchModel
    @ObservedObject var preview: Preview
    @ObservedObject var control: Control

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ZStack(alignment: .top) {
                    if let image = preview.image, !preview.showPreviewDisconnected {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(.white.opacity(0.08))
                            .aspectRatio(9 / 16, contentMode: .fit)
                            .overlay(Text("Open Days on iPhone").font(.footnote).foregroundStyle(.secondary))
                    }
                    if !preview.daysShot.isEmpty, !preview.showPreviewDisconnected {
                        Text(preview.daysShot)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .foregroundStyle(preview.daysShot.hasPrefix("calm") ? .orange : .white)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(4)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                if preview.daysCameraOff {
                    Text("Camera off. Unlock iPhone and open Days.")
                        .font(.footnote.bold())
                        .multilineTextAlignment(.center)
                        .padding(8)
                        .frame(maxWidth: .infinity)
                        .background(.red, in: RoundedRectangle(cornerRadius: 10))
                }
                HStack {
                    Circle().fill(control.isRecording ? .red : .gray).frame(width: 8, height: 8)
                    Text(control.isRecording ? preview.recordingLength : "Not recording")
                        .font(.footnote.monospacedDigit())
                    Spacer()
                }
                Button {
                    model.setIsRecording(value: !control.isRecording)
                } label: {
                    Label(control.isRecording ? "Stop" : "Record",
                          systemImage: control.isRecording ? "stop.fill" : "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .tint(control.isRecording ? .gray : .red)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 4)
        }
    }
}

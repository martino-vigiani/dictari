import SwiftUI

/// What happened on the left, the one way back on the right. Values in, one closure out, so the
/// longest translations can be rendered without a dictation.
struct PillOfferView: View {
    let offer: PillOffer
    /// Already localized. Two lines at most: German and Russian need the second one.
    let message: String
    let perform: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if offer == .retryTranscription {
                Image(systemName: "waveform.slash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Mono.pillOn(0.7))
                    .accessibilityHidden(true)
            }
            Text(message)
                .font(Typo.pillControl)
                .foregroundStyle(Mono.pillOn(0.7))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: perform) {
                label
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Mono.pillOn())
                    .fixedSize()
                    .padding(.horizontal, PillGeometry.offerButtonPadding)
                    .frame(height: 24)
                    .background(Capsule().fill(Mono.pillOn(0.14)))
                    .contentShape(Capsule())
            }
            .buttonStyle(PillRecordingButtonStyle())
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(width: PillGeometry.offerWidth(offer), height: PillGeometry.messageHeight)
        .accessibilityElement(children: .contain)
    }

    private var label: Text {
        switch offer {
        case .undoDiscard: Text("Undo")
        case .retryTranscription: Text("Try again")
        }
    }
}

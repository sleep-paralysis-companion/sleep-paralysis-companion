import SwiftUI

struct SleepWakeUpWindowRow: View {
    @Binding var minutes: Int?
    let identifier: String

    var body: some View {
        HStack {
            Text("Wake-up window")
                .font(AppFont.inter(size: 13, relativeTo: .footnote))
                .foregroundStyle(Color.white.opacity(0.65))
            Spacer()
            Menu {
                ForEach([5, 10, 15, 30], id: \.self) { choice in
                    Button("\(choice) min") {
                        minutes = choice
                    }
                }
            } label: {
                Text("\(minutes ?? 15) min")
                    .font(AppFont.inter(size: 13, relativeTo: .footnote, weight: .medium))
                    .foregroundStyle(Color(red: 0.72, green: 0.58, blue: 1))
                    .padding(.vertical, 10)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier(identifier)
        }
    }
}

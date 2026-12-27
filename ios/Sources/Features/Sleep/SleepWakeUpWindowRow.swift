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
                Button("Off") { minutes = nil }
                ForEach([5, 10, 15, 30], id: \.self) { choice in
                    Button("\(choice) min") {
                        minutes = choice
                    }
                }
            } label: {
                Text(minutes.map { "\($0) min" } ?? "Off")
                    .font(AppFont.inter(size: 13, relativeTo: .footnote, weight: .medium))
                    .foregroundStyle(Color(red: 0.72, green: 0.58, blue: 1))
                    .padding(.vertical, 10)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Wake-up window")
            .accessibilityValue(minutes.map { "\($0) minutes before" } ?? "Off")
            .accessibilityIdentifier(identifier)
        }
    }
}

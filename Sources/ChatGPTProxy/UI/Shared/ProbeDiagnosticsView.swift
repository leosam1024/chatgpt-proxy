import SwiftUI

struct ProbeDiagnosticsView: View {
    let result: HTTPProbeResult

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(result.diagnostics.indices, id: \.self) { index in
                let step = result.diagnostics[index]
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: step.state == .passed ? "checkmark.circle.fill" : step.state == .failed ? "exclamationmark.circle.fill" : "minus.circle")
                        .foregroundStyle(step.state == .passed ? Color.green : step.state == .failed ? Color.orange : .secondary)
                        .accessibilityHidden(true)
                    Text(step.title).frame(width: 62, alignment: .leading)
                    Text(step.detail).foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
                }.font(.callout).accessibilityElement(children: .combine)
            }
            if let suggestion = result.suggestion {
                Text(suggestion).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
            }
        }
    }
}

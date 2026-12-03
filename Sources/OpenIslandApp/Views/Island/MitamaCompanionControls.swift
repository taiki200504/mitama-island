import SwiftUI
import OpenIslandCore

struct MitamaCompanionControls: View {
    let model: AppModel
    @State private var snapshot: MitamaCompanionState?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let snapshot, snapshot.hasDecision || snapshot.isRecording {
                HStack(spacing: 10) {
                    if snapshot.hasDecision {
                        Button(action: model.openFirstMitamaDecision) {
                            Label(model.lang.t("island.header.openFirstDecision"), systemImage: "checklist")
                        }
                        .buttonStyle(.bordered)
                    }

                    Spacer(minLength: 0)

                    if snapshot.isRecording {
                        Label(model.lang.t("island.header.recording"), systemImage: "mic.fill")
                            .foregroundStyle(IslandDesignPalette.critical)

                        if snapshot.canStopRecording {
                            Button(action: { model.stopMitamaCompanionRecording(snapshot) }) {
                                Label(model.lang.t("island.header.stopMacRecording"), systemImage: "stop.fill")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .controlSize(.small)
                .font(.islandText(size: 11, weight: .semibold))
                .foregroundStyle(V6Palette.paper)
                .padding(.bottom, 4)
            }
        }
        .task {
            while !Task.isCancelled {
                let current = model.mitamaCompanionState
                if current != snapshot {
                    snapshot = current
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}

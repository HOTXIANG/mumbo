import AVFoundation
import CoreAudioKit
import MumboCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Parameter sliders, stage gain control, and optional macOS custom AUv3 UI embed.
public struct AudioPluginParameterSheet: View {
    @ObservedObject var rackManager: AudioPluginRackManager
    public let plugin: MumboTrackPlugin
    public let trackKey: String

    @Environment(\.dismiss) private var dismiss
    @State private var stageGain: Float
    @State private var mix: Float
    @State private var showCustomUI: Bool = false
    #if os(macOS)
    @State private var customViewController: NSViewController?
    @State private var didCheckCustomUI: Bool = false
    #endif

    public init(
        rackManager: AudioPluginRackManager,
        plugin: MumboTrackPlugin,
        trackKey: String
    ) {
        self.rackManager = rackManager
        self.plugin = plugin
        self.trackKey = trackKey
        _stageGain = State(initialValue: plugin.stageGain)
        _mix = State(initialValue: plugin.mix)
    }

    private var parameters: [MumboPluginParameterInfo] {
        rackManager.parameterStateByPlugin[plugin.id] ?? []
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Stage Output") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Stage Gain")
                            Spacer()
                            Text("\(Int((stageGain * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(stageGain > 1.0 ? .orange : .secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(stageGain) },
                                set: { newVal in
                                    stageGain = Float(newVal)
                                    rackManager.setStageGain(Float(newVal), for: plugin.id, on: trackKey)
                                }
                            ),
                            in: 0.0...2.0,
                            step: 0.02
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Wet / Dry Mix")
                            Spacer()
                            Text("\(Int((mix * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(mix) },
                                set: { newVal in
                                    mix = Float(newVal)
                                    rackManager.setMix(Float(newVal), for: plugin.id, on: trackKey)
                                }
                            ),
                            in: 0.0...1.0,
                            step: 0.01
                        )
                    }
                }

                #if os(macOS)
                if let customViewController {
                    Section {
                        Toggle("Show Custom Plugin UI", isOn: $showCustomUI)
                        if showCustomUI {
                            MacAudioUnitViewRepresentable(viewController: customViewController)
                                .frame(minHeight: 260)
                        }
                    }
                }
                #endif

                Section("Parameters") {
                    if parameters.isEmpty {
                        Text(rackManager.loadedAudioUnits[plugin.id] == nil
                            ? "Plugin is not currently loaded (Safe Mode or bypassed)."
                            : "This Audio Unit exposes no generic parameters.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(parameters) { param in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(param.name)
                                        .font(.subheadline)
                                    Spacer()
                                    Text(String(format: "%.2f", param.value))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Slider(
                                    value: Binding(
                                        get: { Double(param.value) },
                                        set: { newVal in
                                            rackManager.setParameterValue(
                                                Float(newVal),
                                                address: param.id,
                                                for: plugin.id,
                                                on: trackKey
                                            )
                                        }
                                    ),
                                    in: Double(param.minValue)...Double(param.maxValue)
                                )
                            }
                        }
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 460, minHeight: 420)
            #endif
            .navigationTitle(plugin.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .task {
            rackManager.refreshParameters(for: plugin.id)
            #if os(macOS)
            if !didCheckCustomUI, let unit = rackManager.loadedAudioUnits[plugin.id] {
                didCheckCustomUI = true
                let vc = await unit.auAudioUnit.requestViewController()
                self.customViewController = vc
            }
            #endif
        }
    }
}

#if os(macOS)
private struct MacAudioUnitViewRepresentable: NSViewControllerRepresentable {
    let viewController: NSViewController

    func makeNSViewController(context: Context) -> NSViewController {
        viewController
    }

    func updateNSViewController(_ nsViewController: NSViewController, context: Context) {}
}
#endif

import SwiftUI

enum Appearance: String {
    case system, light, dark

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension Color {
    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    static let walkBackground = adaptive(light: .systemGroupedBackground,
        dark: UIColor(red: 0.063, green: 0.094, blue: 0.176, alpha: 1))
    static let leftInk = adaptive(light: UIColor(red: 0.02, green: 0.32, blue: 0.61, alpha: 1),
        dark: UIColor(red: 0.46, green: 0.79, blue: 1, alpha: 1))
    static let rightInk = adaptive(light: UIColor(red: 0.63, green: 0.24, blue: 0.04, alpha: 1),
        dark: UIColor(red: 1, green: 0.67, blue: 0.46, alpha: 1))
}

struct SettingsView: View {
    @EnvironmentObject private var audio: CuePlayer
    @EnvironmentObject private var history: WalkHistory
    @State private var showingSimulator = false
    @AppStorage("cueVolume") private var volume = 1.0
    @AppStorage("simulationSpeed") private var speed = 1
    @AppStorage("saveWalks") private var saveWalks = true
    @AppStorage("saveRehearsals") private var saveRehearsals = true
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage("distanceUnits") private var units = DistanceUnits.metric
    @AppStorage("keepAwake") private var keepAwake = true
    @AppStorage("pocketMode") private var pocketMode = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Display") {
                    Picker("Appearance", selection: $appearance) {
                        Text("System").tag(Appearance.system)
                        Text("Light").tag(Appearance.light)
                        Text("Dark").tag(Appearance.dark)
                    }.pickerStyle(.segmented)
                    Picker("Distance", selection: $units) {
                        Text("km / m").tag(DistanceUnits.metric)
                        Text("mi / ft").tag(DistanceUnits.imperial)
                    }
                }
                Section {
                    LabeledContent("Cue volume", value: volume.formatted(.percent.precision(.fractionLength(0))))
                    Slider(value: $volume, in: 0.1...1, step: 0.05) {
                        Text("Cue volume")
                    }.accessibilityValue(volume.formatted(.percent.precision(.fractionLength(0))))
                    Button { audio.play(.leftNow) } label: {
                        Label("Preview left turn", systemImage: "speaker.wave.2.fill")
                    }
                    Text(audio.status).font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("Headphones")
                } footer: {
                    Text("Adjusts AirCompass cues and replays without changing your music volume.")
                }
                Section {
                    Toggle("Pocket mode", isOn: $pocketMode)
                    Toggle("Keep screen awake", isOn: $keepAwake)
                } header: {
                    Text("Walking")
                } footer: {
                    Text("Pocket mode keeps live GPS and cues active when locked or using another app. Switching tabs pauses guidance. Simulations always pause on lock.")
                }
                Section("Simulation") {
                    Button { showingSimulator = true } label: {
                        Label("Simulate Walk", systemImage: "play.circle.fill").frame(minHeight: 44)
                    }
                    Picker("Default simulation speed", selection: $speed) {
                        ForEach([1, 2, 5, 10], id: \.self) { Text("\($0)×").tag($0) }
                    }
                }
                Section {
                    Toggle("Save walks", isOn: $saveWalks)
                    Toggle("Save rehearsals", isOn: $saveRehearsals)
                } header: {
                    Text("Local history")
                } footer: {
                    Text("Turn off saving to skip new sessions and any session you finish while off. Existing Soundprints stay on this iPhone. Delete them in History.")
                }
                Section("About") {
                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                       let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                        LabeledContent("AirCompass", value: "\(version) (\(build))")
                    }
                    Text("Walk history stays on this iPhone. Search and directions use Apple Maps. With location access, destination search favors nearby places. Simulations use no GPS.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.walkBackground)
            .navigationTitle("Settings")
            .sheet(isPresented: $showingSimulator) { WalkSimulator(history: history) }
            .onAppear { audio.checkOutput() }
            .onDisappear { audio.stop("Preview stopped.") }
        }
    }
}

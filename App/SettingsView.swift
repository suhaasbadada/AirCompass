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
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage("distanceUnits") private var units = DistanceUnits.metric
    @AppStorage("keepAwake") private var keepAwake = true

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
                        Text("Kilometers · m").tag(DistanceUnits.metric)
                        Text("Miles · ft").tag(DistanceUnits.imperial)
                    }
                }
                Section {
                    Toggle("Keep screen awake", isOn: $keepAwake)
                } header: {
                    Text("Walking & simulation")
                } footer: {
                    Text("Only while guidance is active. Locking your phone or leaving Walk pauses guidance.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.walkBackground)
            .navigationTitle("Settings")
        }
    }
}

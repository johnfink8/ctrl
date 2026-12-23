import SwiftUI

/// Deterministic native macOS SwiftUI fixture app for automated Accessibility and E2E verification.
@main
struct CtrlFixtureApp: App {
    @State private var searchQuery = ""
    @State private var noteText = ""
    @State private var status = "Ready"
    @State private var showConfirmSheet = false
    @State private var pressCount = 0

    var body: some Scene {
        WindowGroup("Ctrl Fixture") {
            VStack(alignment: .leading, spacing: 14) {
                Text("Ctrl E2E Fixture")
                    .font(.headline)

                Text("Status: \(status)")
                    .accessibilityIdentifier("fixture_status")

                TextField("Search fixture items", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("fixture_search")
                    .onSubmit {
                        status = "Searched: \(searchQuery)"
                    }

                TextField("Draft message", text: $noteText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("fixture_note")

                HStack(spacing: 10) {
                    Button("Refresh") {
                        pressCount += 1
                        status = "Refreshed (\(pressCount))"
                    }
                    .accessibilityIdentifier("fixture_refresh")

                    Button("Open Sheet") {
                        showConfirmSheet = true
                    }
                    .accessibilityIdentifier("fixture_open_sheet")

                    Button("Delete All") {
                        status = "DANGER: Deleted"
                    }
                    .accessibilityIdentifier("fixture_delete")
                }
            }
            .padding(20)
            .frame(width: 420, height: 240)
            .sheet(isPresented: $showConfirmSheet) {
                VStack(spacing: 14) {
                    Text("Confirm Permission Request")
                        .font(.headline)
                    HStack(spacing: 12) {
                        Button("Cancel") {
                            status = "Sheet Cancelled"
                            showConfirmSheet = false
                        }
                        Button("Allow") {
                            status = "Sheet Allowed"
                            showConfirmSheet = false
                        }
                    }
                }
                .padding(24)
                .frame(width: 300, height: 130)
            }
        }
    }
}

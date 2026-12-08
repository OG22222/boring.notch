//
//  ClaudeSettingsView.swift
//  boringNotch
//

import Defaults
import SwiftUI

struct ClaudeSettingsView: View {
    @Default(.claudeActivityEnabled) private var enabled
    @ObservedObject private var manager = ClaudeActivityManager.shared

    /// Preview picker selection; "live" means no override.
    @State private var preview: String = "live"

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .claudeActivityEnabled) {
                    Text("Show Claude Code activity in the notch")
                }
            } footer: {
                Text("Claude Code hooks ping this app on 127.0.0.1:\(String(ClaudeActivityManager.port)) with only a session ID, event name and tool name. Nothing leaves your Mac, and Claude Code is never slowed or blocked.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Status") {
                LabeledContent("Listener") {
                    Text(enabled ? (manager.isListening ? "Listening" : "Starting…") : "Off")
                        .foregroundStyle(manager.isListening ? .green : .secondary)
                }
                LabeledContent("Showing", value: manager.displayState.label)
                LabeledContent("Active sessions", value: "\(manager.activeSessionCount)")
                if let last = manager.lastEventDescription {
                    LabeledContent("Last event", value: last)
                }
            }

            Section {
                Picker("Preview state", selection: $preview) {
                    Text("Live").tag("live")
                    ForEach(ClaudeActivityState.allCases.filter { $0 != .idle }) { state in
                        Text(state.label).tag(state.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: preview) { _, value in
                    manager.previewState = ClaudeActivityState(rawValue: value)
                }
            } header: {
                Text("Debug")
            } footer: {
                Text("Forces the closed notch into a state so you can check how it looks. Resets when you leave this page.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear {
            preview = "live"
            manager.previewState = nil
        }
        .navigationTitle("Claude Code")
    }
}

import SwiftUI

/// Claude → Weekly Tidy…: what the last run found, and what to do with it.
struct WeeklyTidyView: View {
    @ObservedObject private var tidy = WeeklyTidy.shared
    @State private var confirmTrash: WeeklyTidy.ProjectResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Weekly tidy").font(.title2.bold())
                    Text(statusLine).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Every Sunday morning", isOn: $tidy.enabled)
                    .toggleStyle(.switch)
                Button(tidy.running ? "Running…" : "Run Now") { tidy.run() }
                    .disabled(tidy.running)
            }
            Text("Conversations quiet for three days or more are read as a short digest — title, first "
                 + "question, last messages — and judged done or still open by Claude (Sonnet, on the "
                 + "account in use, no tools). Done ones are hidden, not deleted. Pinned and open ones are "
                 + "left alone.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem = tidy.problem {
                Text(problem).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if let report = tidy.report, !report.projects.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(report.projects) { project in
                            projectCard(project)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else {
                Spacer()
                Text(tidy.report == nil ? "No run yet. Run Now reviews every quiet conversation once."
                                        : "Nothing left to review from the last run.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 540)
        .alert("Move these conversations to the Trash?", isPresented: Binding(
            get: { confirmTrash != nil }, set: { if !$0 { confirmTrash = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let project = confirmTrash { tidy.trashDone(in: project.path) }
                confirmTrash = nil
            }
            Button("Cancel", role: .cancel) { confirmTrash = nil }
        } message: {
            Text("\(confirmTrash?.done.count ?? 0) conversations in \(confirmTrash?.name ?? ""). "
                 + "They can be restored from the Trash in Finder.")
        }
    }

    private var statusLine: String {
        if let progress = tidy.progress { return progress }
        guard let report = tidy.report else { return tidy.enabled ? "Runs on Sunday morning." : "Off." }
        let date = report.date.formatted(date: .abbreviated, time: .shortened)
        var line = "Last run \(date): \(report.reviewed) reviewed, \(report.hiddenCount) hidden, "
            + "\(report.openCount) still open"
        if report.costUSD > 0 { line += String(format: " · about $%.2f at API prices", report.costUSD) }
        return line
    }

    @ViewBuilder
    private func projectCard(_ project: WeeklyTidy.ProjectResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(project.name).font(.headline)
                Text(project.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer()
            }
            if !project.summary.isEmpty {
                Text(project.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if !project.open.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(project.open) { session in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.title).font(.callout.weight(.medium))
                            ForEach(session.items, id: \.self) { item in
                                Text("• \(item)").font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    HStack {
                        Button("Start a Session With These") { tidy.startSession(for: project.path) }
                            .help("Opens a new session in this project with the open items typed in, not sent.")
                        Button("Dismiss") { tidy.dismissOpen(in: project.path) }
                            .help("Take these off the list. The conversations stay as they are.")
                    }
                }
            }
            if !project.done.isEmpty {
                DisclosureGroup("Hidden as done (\(project.done.count))") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(project.done) { session in
                            HStack {
                                Text(session.title).font(.callout).lineLimit(1)
                                Spacer()
                                Button("Show Again") { tidy.showAgain(session.id) }
                                    .buttonStyle(.link)
                            }
                        }
                        Button("Move These to the Trash…") { confirmTrash = project }
                            .padding(.top, 4)
                    }
                    .padding(.top, 4)
                }
                .font(.callout)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }
}

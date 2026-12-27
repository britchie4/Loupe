import AppKit
import SwiftUI

// Weekend Planner, the sample app in Loupe's public pictures. Same window as in November 2026,
// plus launch options to stage a picture:
//   -scene buttons | rows | single     what the footer and the list look like
//   -width 440                         window width in points
//   -remind NO                         leave out the checkbox (for a narrower window)
//   -left 80 -top 120                  the window's top-left corner on screen (points, from the top)
//   -look light | dark
//   -plans 1,3                         which plans to list (all four otherwise)

private let options = UserDefaults.standard
private let sceneName = options.string(forKey: "scene") ?? "single"
private let showsReminder = options.object(forKey: "remind") == nil || options.bool(forKey: "remind")
private let contentWidth = CGFloat(options.object(forKey: "width") == nil ? 440 : options.double(forKey: "width"))

struct Plan: Identifiable {
    let id = UUID()
    let day: String
    let title: String
    let symbol: String
}

private let allPlans = [
    Plan(day: "Saturday", title: "Farmers market", symbol: "basket"),
    Plan(day: "Saturday", title: "Lunch with Sam", symbol: "fork.knife"),
    Plan(day: "Sunday", title: "Hike the ridge trail", symbol: "figure.hiking"),
    Plan(day: "Sunday", title: "Movie night", symbol: "popcorn"),
]
/// -plans 1,3 shows only the first and third, for a shorter window
private let plans = (options.string(forKey: "plans") ?? "1,2,3,4").split(separator: ",").compactMap { Int($0) }.map { allPlans[$0 - 1] }

struct PlanRow: View {
    let plan: Plan
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: plan.symbol)
                .font(.system(size: 15))
                .frame(width: 24)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(plan.title).font(.body)
                Text(plan.day).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
    }
}

struct PlannerView: View {
    @State private var remind = false
    /// Four rows, each 52 points and a line
    private let listHeight = CGFloat(options.object(forKey: "listHeight") == nil ? 212 : options.double(forKey: "listHeight"))

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Weekend Planner")
                .font(.system(size: 28, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            list
            footer
        }
        .padding(24)
        .frame(width: contentWidth)
    }

    @ViewBuilder private var list: some View {
        if sceneName == "rows" {
            // A real list, so each plan is one row to Loupe. The lines are drawn by the rows
            // themselves, so they start and end where the other scenes' lines do.
            List(plans) { plan in
                VStack(spacing: 0) {
                    PlanRow(plan: plan)
                    Divider()
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 10)
            .frame(height: listHeight)
            .padding(.horizontal, -8)
        } else {
            VStack(spacing: 0) {
                ForEach(plans) { plan in
                    PlanRow(plan: plan)
                    Divider()
                }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if sceneName == "buttons" {
            // Three buttons that don't match, which is what the note asks to fix
            HStack(spacing: 10) {
                if showsReminder { Toggle("Remind me", isOn: $remind).toggleStyle(.checkbox) }
                Spacer()
                Button("Share") {}.controlSize(.small)
                Button("Print") {}.controlSize(.large)
                Button("Save Plan") {}
            }
        } else {
            HStack {
                if showsReminder { Toggle(contentWidth < 340 ? "Remind me" : "Remind me on Friday", isOn: $remind).toggleStyle(.checkbox) }
                Spacer()
                Button("Save Plan") {}
            }
        }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: options.string(forKey: "look") == "dark" ? .darkAqua : .aqua)
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Weekend Planner"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlannerView())
        window.setContentSize(window.contentView!.fittingSize)
        let screen = NSScreen.screens[0].frame
        window.setFrameTopLeftPoint(NSPoint(x: options.double(forKey: "left"), y: screen.maxY - options.double(forKey: "top")))
        window.orderFront(nil)
        window.makeKey()
        window.makeFirstResponder(nil)
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

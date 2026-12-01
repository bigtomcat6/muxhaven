import Foundation
import AppKit
import SwiftUI
import SwiftTerm
import CoreGraphics
import MuxHavenCore
import MuxHavenHost

@main struct BenchmarkApplication {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = BenchmarkDelegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor final class BenchmarkDelegate:NSObject,NSApplicationDelegate {
    let root = URL(fileURLWithPath:CommandLine.arguments[1])
    var window:NSWindow!
    var model:AppModel!
    var controller:Task<Void,Never>?
    var stopWatch:Timer?
    func applicationDidFinishLaunching(_ notification:Notification) {
        do {
            let config = try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("condition.json"))) as! [String:Any]
            let paths = try HostServicePaths(namespace:config["namespace"] as! String,base:root)
            model = AppModel(host:RemoteTerminalHost(paths:paths),isDemo:false,preferencesStore:PreferencesStore(directory:root.appendingPathComponent("preferences")))
            NSWindow.allowsAutomaticWindowTabbing = false
            NSApp.setActivationPolicy(.regular)
            window = NSWindow(contentViewController:NSHostingController(rootView:ContentView(model:model)))
            window.setFrame(NSRect(x:60,y:60,width:1100,height:720),display:true)
            window.title = "MuxHaven owned responsiveness benchmark"
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps:true)
            stopWatch = Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self,FileManager.default.fileExists(atPath:self.root.appendingPathComponent("stop").path) {
                        self.controller?.cancel()
                    }
                }
            }
            controller = Task { await self.measure(config) }
        } catch { fail(error) }
    }
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply { .terminateNow }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool { false }
    enum Failure:Error {case deadline(String),grid(Int,Int),unexpectedWindowState}
    func terminal(in view:NSView?) -> FocusTrackingTerminalView? {
        guard let view else {return nil}
        if let terminal = view as? FocusTrackingTerminalView {return terminal}
        for child in view.subviews { if let found = terminal(in:child) {return found} }
        return nil
    }
    func view() async throws -> FocusTrackingTerminalView {
        let until = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < until {
            try Task.checkCancellation()
            if let value = terminal(in:window.contentView) {return value}
            try await Task.sleep(for:.milliseconds(2))
        }
        throw Failure.deadline("view")
    }
    func changedView(from old:FocusTrackingTerminalView) async throws -> FocusTrackingTerminalView {
        let until = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < until {
            try Task.checkCancellation()
            if let value = terminal(in:window.contentView),value !== old {return value}
            try await Task.sleep(for:.milliseconds(2))
        }
        throw Failure.deadline("replacement view")
    }
    func contains(_ value:String,in view:FocusTrackingTerminalView)->Bool {
        let terminal = view.terminalDimensions
        let start = value.hasPrefix("E") ? max(0,terminal.rows-4) : 0
        return view.visibleRowsText(start..<terminal.rows).contains { $0.contains(value) }
    }
    func wait(_ marker:String,in view:FocusTrackingTerminalView) async throws {
        let until = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < until {
            try Task.checkCancellation()
            if contains(marker,in:view) {return}
            try await Task.sleep(for:.milliseconds(2))
        }
        diagnosticDump(marker, held:view)
        throw Failure.deadline(marker)
    }

    func diagnosticDump(_ marker:String,held:FocusTrackingTerminalView?) {
        var value = snapshot()
        value["marker"] = marker
        value["events"] = BenchmarkInputAudit.events
        value["readOnly"] = model.readOnlySessions.map { String(describing:$0) }
        value["route"] = String(describing:model.route)
        value["connectionProblem"] = String(describing:model.connectionProblem)
        value["sessions"] = model.sessions.map { ["id":String(describing:$0.id),"live":$0.process.isLive] as [String:Any] }
        if let held {
            value["sameView"] = terminal(in:window.contentView) === held
            value["grid"] = [held.terminalDimensions.cols,held.terminalDimensions.rows]
            value["lastRows"] = held.visibleRowsText(max(0,held.terminalDimensions.rows-6)..<held.terminalDimensions.rows)
        }
        let filename = FileManager.default.fileExists(atPath:root.appendingPathComponent("diagnostic-timeout.json").path) ? "diagnostic-catch.json" : "diagnostic-timeout.json"
        try? save(filename,value)
    }

    func fit(_ columns:Int,_ rows:Int) async throws {
        for _ in 0..<12 {
            let view = try await view(), terminal = view.terminalDimensions
            if terminal.cols == columns && terminal.rows == rows {return}
            let optimal = view.getOptimalFrameSize(),frame = window.frame
            let width = optimal.width/CGFloat(terminal.cols),height = optimal.height/CGFloat(terminal.rows)
            window.setFrame(NSRect(x:frame.minX,y:frame.minY,width:frame.width+CGFloat(columns-terminal.cols)*width,height:frame.height+CGFloat(rows-terminal.rows)*height),display:true)
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for:.milliseconds(150))
        }
        let terminal = try await view().terminalDimensions
        throw Failure.grid(terminal.cols,terminal.rows)
    }
    func save(_ name:String,_ value:[String:Any]) throws {
        try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]).write(to:root.appendingPathComponent(name),options:.atomic)
    }
    func snapshot()->[String:Any] {
        var value = AppBenchmarkMetrics.snapshot()
        value["library"] = MuxHavenHost.BenchmarkMetrics.snapshot()
        value["windowVisible"] = window.isVisible
        value["occluded"] = !window.occlusionState.contains(.visible)
        value["modelVisible"] = model.windowIsVisible
        return value
    }
    func measure(_ config:[String:Any]) async {
        do {
            await model.start()
            let sessions = try JSONDecoder().decode([TerminalSession].self,from:Data(contentsOf:root.appendingPathComponent("seed.json")))
            let columns = config["columns"] as! Int,rows = config["rows"] as! Int,visible = config["visible"] as! Bool
            let warmup = config["warmup"] as! Double,seconds = config["seconds"] as! Double
            let until = ContinuousClock.now + .seconds(10)
            while model.sessions.count != sessions.count,ContinuousClock.now < until {try await Task.sleep(for:.milliseconds(10))}
            guard model.sessions.count == sessions.count else {throw Failure.deadline("catalogue")}
            model.restorePrompt = false
            model.open(sessions[0].id)
            try await fit(columns,rows)
            let busy = try await view();try await wait("MH_BUSY_",in:busy)
            if !visible {window.orderOut(nil)}
            try await Task.sleep(for:.seconds(warmup))
            guard model.windowIsVisible == visible else {throw Failure.unexpectedWindowState}
            var initial = snapshot()
            initial["columns"] = busy.terminalDimensions.cols;initial["rows"] = busy.terminalDimensions.rows
            initial["font"] = busy.font.fontName;initial["fontSize"] = busy.font.pointSize
            initial["metalRenderer"] = busy.isUsingMetalRenderer;initial["renderLoop"] = busy.isUsingRenderLoop
            let display = (NSScreen.main?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            initial["displayRefreshHz"] = CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0
            initial["reduceMotion"] = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            initial["screen"] = ["width":window.screen?.frame.width ?? NSScreen.main?.frame.width ?? 0,"height":window.screen?.frame.height ?? NSScreen.main?.frame.height ?? 0,"scale":window.backingScaleFactor]
            initial["appIdentity"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(model.applicationBuildIdentity))
            initial["hostIdentity"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(await model.host.runtimeInfo()))
            try save("measure-ready.json",initial)
            let readyDeadline = ContinuousClock.now + .seconds(8)
            while !FileManager.default.fileExists(atPath:root.appendingPathComponent("host-start-ack").path) {
                guard ContinuousClock.now < readyDeadline else {throw Failure.deadline("Host start sample")}
                try await Task.sleep(for:.milliseconds(2))
            }
            let startSample = snapshot()
            for (key,value) in startSample {initial[key] = value}
            try save("measure-start.json",initial)
            let start = ContinuousClock.now
            var input:[Double] = [],switches:[Double] = [],resources:[[String:Any]] = []
            var index = 0
            while start.duration(to:ContinuousClock.now) < .seconds(seconds) {
                let current = try await view(),sent = ContinuousClock.now
                BenchmarkInputAudit.synthetic = true
                current.terminalDelegate?.send(source:current,data:Array((String(index)+"\n").utf8)[...])
                BenchmarkInputAudit.synthetic = false
                try await wait(String(format:"E%06dZ",index),in:current)
                input.append(Self.ms(sent.duration(to:ContinuousClock.now)))
                if index%2 == 0 {resources.append(snapshot())}
                if visible && sessions.count > 1 && index%12 == 6 {
                    let sent = ContinuousClock.now
                    model.open(sessions.last!.id)
                    let idle = try await changedView(from:current);try await wait("MH_IDLE_",in:idle)
                    switches.append(Self.ms(sent.duration(to:ContinuousClock.now)))
                    model.open(sessions[0].id)
                    let restored = try await changedView(from:idle);try await wait("MH_BUSY_",in:restored)
                }
                index += 1
                try await Task.sleep(until:start + .milliseconds(index*(config["inputIntervalMs"] as? Int ?? 500)),clock:.continuous)
            }
            var result = snapshot()
            result["duration"] = Self.ms(start.duration(to:ContinuousClock.now))/1000
            try save("measure-window-end.json",result)
            let endDeadline = ContinuousClock.now + .seconds(8)
            while !FileManager.default.fileExists(atPath:root.appendingPathComponent("host-end-ack").path) {
                guard ContinuousClock.now < endDeadline else {throw Failure.deadline("Host end sample")}
                try await Task.sleep(for:.milliseconds(2))
            }
            // Prove actual full scrollback survives a fresh attachment after measurement.
            if !visible {window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)}
            model.goHome()
            let detachDeadline = ContinuousClock.now + .seconds(8)
            while terminal(in:window.contentView) != nil {
                guard ContinuousClock.now < detachDeadline else {throw Failure.deadline("view detachment")}
                try await Task.sleep(for:.milliseconds(2))
            }
            model.open(sessions[0].id)
            let restored = try await view();try await wait("MH_BUSY_",in:restored)
            let terminal = restored.terminalDimensions
            result["columns"] = terminal.cols;result["rows"] = terminal.rows;result["sessions"] = sessions.count
            let history = restored.terminalContentSnapshot(region:.history(maximumScrollbackRows:2000))
            result["history_rows"] = history.map { snapshot in snapshot.rows.filter { $0.absoluteRow < snapshot.liveTopRow }.count } ?? 0
            result["input_ms"] = input;result["switch_ms"] = switches;result["resources"] = resources
            result["client_eof"] = model.connectionProblem != nil || model.sessions.contains(where:{!$0.process.isLive})
            try save("measure-end.json",result)
            if let returns = config["foregroundReturns"] as? Int,returns > 0 {
                var values:[Double] = []
                for repeatIndex in 0..<returns {
                    window.orderOut(nil)
                    try save("foreground-progress.json",["repeat":repeatIndex,"state":"background","uptime":ProcessInfo.processInfo.systemUptime])
                    try await Task.sleep(for:.seconds(300))
                    let sent = ContinuousClock.now
                    window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
                    let current = try await view()
                    BenchmarkInputAudit.synthetic = true
                    current.terminalDelegate?.send(source:current,data:Array((String(800000+repeatIndex)+"\n").utf8)[...])
                    BenchmarkInputAudit.synthetic = false
                    try await wait(String(format:"E%06dZ",800000+repeatIndex),in:current)
                    values.append(Self.ms(sent.duration(to:ContinuousClock.now)))
                    try await Task.sleep(for:.seconds(1))
                }
                try save("foreground-results.json",["backgroundSeconds":300,"return_to_new_echo_ms":values])
            }
            try await model.prepareToQuit(ending:nil)
            stopWatch?.invalidate();NSApp.terminate(nil)
        } catch {
            diagnosticDump(String(describing:error),held:terminal(in:window.contentView))
            try? await model.prepareToQuit(ending:nil)
            fail(error)
        }
    }
    func fail(_ error:any Error) {
        try? save("error.json",["error":String(describing:error)])
        stopWatch?.invalidate();NSApp.terminate(nil)
    }
    static func ms(_ duration:Duration)->Double {Double(duration.components.seconds)*1000+Double(duration.components.attoseconds)/1e15}
}

@MainActor enum BenchmarkInputAudit {
    static var synthetic = false
    static var events:[[String:Any]] = []
    static func noteSend(source:TerminalView,data:ArraySlice<UInt8>,controlling:Bool,allowsInput:Bool) {
        var event:[String:Any] = ["uptime":ProcessInfo.processInfo.systemUptime,"driver":synthetic,"bytes":data.count,"controlling":controlling,"allowsInput":allowsInput,"view":ObjectIdentifier(source).hashValue]
        if !synthetic {
            event["singleControl"] = data.count == 1 && data.first! < 32
            event["isCR"] = data.elementsEqual([13]);event["isLF"] = data.elementsEqual([10])
            event["isBackspace"] = data.elementsEqual([8]) || data.elementsEqual([127])
            event["isPrintable"] = data.allSatisfy { $0 >= 32 && $0 < 127 }
            event["stack"] = Thread.callStackSymbols
        }
        events.append(event)
        if events.count > 5000 { events.removeFirst(events.count-5000) }
    }
}

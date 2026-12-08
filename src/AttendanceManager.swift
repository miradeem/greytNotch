import Foundation
import Combine
import UserNotifications

// MARK: - Reminder Milestone Notification Enum

enum ReminderMilestone: String, Identifiable, Codable {
    case oneHour = "1_hour"
    case fifteenMinutes = "15_minutes"
    case completed = "completed"
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .oneHour: return "1 Hour Remaining"
        case .fifteenMinutes: return "15 Minutes Left"
        case .completed: return "8 Hours Completed 🎉"
        }
    }
    
    var subtitle: String {
        switch self {
        case .oneHour: return "Almost there! 1 hour until target checkout."
        case .fifteenMinutes: return "Final stretch! Just 15 minutes remaining."
        case .completed: return "Goal reached! Safe to swipe out for the day."
        }
    }
    
    var icon: String {
        switch self {
        case .oneHour: return "hourglass.bottomhalf.filled"
        case .fifteenMinutes: return "timer"
        case .completed: return "checkmark.seal.fill"
        }
    }
    
    var soundName: String {
        switch self {
        case .oneHour: return "Ping"
        case .fifteenMinutes: return "Ping"
        case .completed: return "Hero"
        }
    }
}

struct AttendanceData: Codable {
    var status: String?          // "TRACKING", "WAITING_FOR_SWIPE", "COMPLETED"
    var date: String?            // "2026-11-06"
    var first_in: String?        // "9:30 AM"
    var first_in_iso: String?    // "2026-11-06T09:30:00"
    var target_out: String?      // "5:30 PM"
    var target_out_iso: String?  // "2026-11-06T17:30:00"
    var last_out: String?        // "6:45 PM"
    var last_out_iso: String?    // "2026-11-06T18:45:00"
    var is_punched_out: Bool?    // true if punched out past 8h
    var required_hours: Double?  // 8.0
    var last_synced: String?     // "05:56 PM"
    var domain: String?          // company domain
    var test_trigger: String?    // "1h", "15m", "8h", "completed"
}

class AttendanceManager: ObservableObject {
    @Published var data: AttendanceData = AttendanceData()
    @Published var elapsedSeconds: Double = 0
    @Published var remainingSeconds: Double = 0
    @Published var progress: Double = 0
    @Published var isCompleted: Bool = false
    @Published var isPunchedOut: Bool = false
    @Published var lastOutTime: String? = nil
    @Published var isSyncing: Bool = false
    @Published var statusMessage: String = "Waiting for swipe..."
    
    var onMilestoneTriggered: ((ReminderMilestone) -> Void)?
    
    private var timer: Timer?
    private var fileWatcherTimer: Timer?
    private var lastFileModDate: Date?
    
    private var notified1Hour = false
    private var notified15Min = false
    private var notifiedCompletion = false
    private var isFirstTick = true
    private var lastTrackedDate: String?
    private var lastTrackedFirstIn: String?

    var statusFilePath: String {
        return ("~/.greythr_status.json" as NSString).expandingTildeInPath
    }
    
    var syncScriptPath: String? {
        // 1. Check sibling greyt_sync.py next to GreytNotch.app (any clone/unzip directory)
        let siblingPath = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("greyt_sync.py")
            .path
        if FileManager.default.fileExists(atPath: siblingPath) {
            return siblingPath
        }

        // 2. Check bundled copy inside GreytNotch.app/Contents/Resources (e.g. if moved to /Applications)
        if let bundledPath = Bundle.main.path(forResource: "greyt_sync", ofType: "py") {
            return bundledPath
        }

        // 3. Fallback to current working directory
        let cwdPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("greyt_sync.py")
            .path
        if FileManager.default.fileExists(atPath: cwdPath) {
            return cwdPath
        }

        return nil
    }

    init() {
        requestNotificationPermission()
        loadStatusFile()
        startTimers()
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func startTimers() {
        // Live second ticker for smooth countdown
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        
        // Watch for file updates every 1 second for instant reaction
        fileWatcherTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkForFileUpdates()
        }
    }

    func checkForFileUpdates() {
        let path = statusFilePath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modDate = attrs[.modificationDate] as? Date else { return }
        
        if lastFileModDate == nil || modDate > (lastFileModDate ?? Date.distantPast) {
            lastFileModDate = modDate
            DispatchQueue.main.async {
                self.loadStatusFile()
            }
        }
    }

    func loadStatusFile() {
        let path = statusFilePath
        guard let fileData = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let decoded = try? JSONDecoder().decode(AttendanceData.self, from: fileData) else {
            return
        }
        
        self.data = decoded
        self.tick()
        
        // Handle instant test trigger if requested
        if let trigger = decoded.test_trigger, !trigger.isEmpty {
            handleTestTrigger(trigger)
        }
    }
    
    private func handleTestTrigger(_ trigger: String) {
        let milestone: ReminderMilestone
        switch trigger.lowercased() {
        case "1h", "1_hour", "onehour":
            milestone = .oneHour
        case "15m", "15_minutes", "fifteenmin":
            milestone = .fifteenMinutes
        default:
            milestone = .completed
        }
        
        // Immediately trigger Dynamic Island pop-up with sound
        triggerMilestone(milestone)
        
        // Clear test_trigger in background so it doesn't fire repeatedly
        DispatchQueue.global(qos: .background).async {
            let path = self.statusFilePath
            guard let fileData = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  var dict = (try? JSONSerialization.jsonObject(with: fileData)) as? [String: Any] else { return }
            dict.removeValue(forKey: "test_trigger")
            if let updated = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
                try? updated.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    func tick() {
        // 1. Midnight clean reset: If data belongs to a previous day, auto-reset
        let dfToday = DateFormatter()
        dfToday.dateFormat = "yyyy-MM-dd"
        let currentDateString = dfToday.string(from: Date())
        if let dataDate = data.date, dataDate != currentDateString {
            statusMessage = "Waiting for door turnstile..."
            elapsedSeconds = 0
            remainingSeconds = 0
            progress = 0
            isCompleted = false
            isPunchedOut = false
            lastOutTime = nil
            return
        }

        guard let iso = data.first_in_iso,
              let firstDate = parseFlexibleDate(iso) else {
            if data.status == "WAITING_FOR_SWIPE" {
                statusMessage = "Waiting for door turnstile..."
            } else {
                statusMessage = "No swipe recorded"
            }
            elapsedSeconds = 0
            remainingSeconds = 0
            progress = 0
            isCompleted = false
            isPunchedOut = false
            lastOutTime = nil
            return
        }

        // Reset notification flags whenever the swipe date or first-in time changes
        let currentDateKey = "\(data.date ?? "")_\(data.first_in ?? "")"
        let previousKey = "\(lastTrackedDate ?? "")_\(lastTrackedFirstIn ?? "")"
        if currentDateKey != previousKey {
            lastTrackedDate = data.date
            lastTrackedFirstIn = data.first_in
            notified1Hour = false
            notified15Min = false
            notifiedCompletion = false
        }

        let reqHours = data.required_hours ?? 8.0
        let totalRequired = reqHours * 3600.0
        let targetDate = firstDate.addingTimeInterval(totalRequired)
        let now = Date()

        // 2. Turnstile Punch-Out check:
        // ONLY stop the elapsed timer if last out has crossed over the 8-hour target mark!
        var hasPunchedOutPast8H = false
        var punchOutDate: Date? = nil
        
        if let lastOutIso = data.last_out_iso, let outDate = parseFlexibleDate(lastOutIso) {
            if outDate >= targetDate {
                hasPunchedOutPast8H = true
                punchOutDate = outDate
            }
        } else if data.is_punched_out == true {
            hasPunchedOutPast8H = true
        }

        self.isPunchedOut = hasPunchedOutPast8H
        self.lastOutTime = data.last_out

        if hasPunchedOutPast8H {
            // FROZEN AT PUNCH-OUT TIME:
            // Workday is complete and turnstile exit occurred past 8 hours!
            let finalElapsed = punchOutDate != nil ? max(totalRequired, punchOutDate!.timeIntervalSince(firstDate)) : max(totalRequired, elapsedSeconds)
            self.elapsedSeconds = finalElapsed
            self.remainingSeconds = 0
            self.progress = 1.0
            self.isCompleted = true
            
            let workedTimeFormatted = formatElapsed()
            if let lo = data.last_out {
                statusMessage = "Punched out at \(lo) (\(workedTimeFormatted))"
            } else {
                statusMessage = "Checked out (\(workedTimeFormatted))"
            }
            
            if !notifiedCompletion {
                notifiedCompletion = true
                notified15Min = true
                notified1Hour = true
            }
            return
        }

        // 3. ACTIVE LIVE COUNTDOWN:
        // Either user is before 8h, or user has reached 8h but NOT punched out yet!
        let elapsed = max(0, now.timeIntervalSince(firstDate))
        let remaining = max(0, totalRequired - elapsed)
        
        self.elapsedSeconds = elapsed
        self.remainingSeconds = remaining
        self.progress = min(1.0, elapsed / totalRequired)
        self.isCompleted = remaining <= 0
        
        // Prevent stale notifications on startup if app is opened long after completion
        if isFirstTick {
            isFirstTick = false
            if isCompleted {
                notifiedCompletion = true
                notified15Min = true
                notified1Hour = true
            }
        }
        
        if isCompleted {
            // Crossed 8 hours, but user has not punched out at the door turnstile yet!
            statusMessage = "8 Hours Complete 🎉"
            if !notifiedCompletion {
                notifiedCompletion = true
                notified15Min = true
                notified1Hour = true
                triggerMilestone(.completed)
            }
        } else {
            statusMessage = "\(formatHoursMinutes(remaining)) left"
            if remaining <= 900 && remaining > 0 && !notified15Min {
                notified15Min = true
                notified1Hour = true
                triggerMilestone(.fifteenMinutes)
            } else if remaining <= 3600 && remaining > 900 && !notified1Hour {
                notified1Hour = true
                triggerMilestone(.oneHour)
            }
        }
    }

    private func triggerMilestone(_ milestone: ReminderMilestone) {
        // 1. Deliver standard macOS user notification (for Notification Center)
        sendNotification(title: milestone.title, body: milestone.subtitle)
        
        // 2. Dispatch Dynamic Island animation pop-up & sound to window controller
        DispatchQueue.main.async {
            self.onMilestoneTriggered?(milestone)
        }
    }

    func formatHoursMinutes(_ seconds: Double) -> String {
        let totalMins = Int(seconds) / 60
        let hrs = totalMins / 60
        let mins = totalMins % 60
        return String(format: "%02dh %02dm", hrs, mins)
    }

    func formatElapsed() -> String {
        let totalMins = Int(elapsedSeconds) / 60
        let hrs = totalMins / 60
        let mins = totalMins % 60
        return String(format: "%02dh %02dm", hrs, mins)
    }

    private func parseFlexibleDate(_ str: String) -> Date? {
        // 1. Try ISO8601 with fractional seconds (e.g. .123456)
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFractional.date(from: str) { return d }

        // 2. Try ISO8601 standard
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]
        if let d = isoStandard.date(from: str) { return d }

        // 3. Try standard DateFormatter patterns
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        let formats = [
            "yyyy-MM-dd'T'HH:mm:ss.SSSSSSZZZZZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSSSS",
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd"
        ]
        for fmt in formats {
            df.dateFormat = fmt
            if let d = df.date(from: str) { return d }
        }

        // 4. Reliable fallback: if first_in has a 12-hour or 24-hour time string ("10:25 AM")
        if let firstInStr = data.first_in {
            for timeFmt in ["h:mm a", "hh:mm a", "H:mm", "HH:mm"] {
                df.dateFormat = timeFmt
                if let t = df.date(from: firstInStr) {
                    let cal = Calendar.current
                    let tComp = cal.dateComponents([.hour, .minute, .second], from: t)
                    var todayComp = cal.dateComponents([.year, .month, .day], from: Date())
                    todayComp.hour = tComp.hour
                    todayComp.minute = tComp.minute
                    todayComp.second = tComp.second
                    if let fullDate = cal.date(from: todayComp) {
                        return fullDate
                    }
                }
            }
        }
        return nil
    }

    func triggerSync() {
        guard !isSyncing else { return }
        isSyncing = true
        runSyncScript(arguments: []) {
            self.isSyncing = false
        }
    }

    func setManualTime(_ timeString: String) {
        runSyncScript(arguments: ["--manual-in", timeString])
    }

    /// Runs greyt_sync.py using a dynamically resolved script and python3 path.
    private func runSyncScript(arguments: [String], onComplete: (() -> Void)? = nil) {
        guard let scriptPath = syncScriptPath else {
            DispatchQueue.main.async {
                onComplete?()
            }
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            let pythonCandidates = [
                "/opt/homebrew/bin/python3",
                "/usr/local/bin/python3",
                "/usr/bin/python3"
            ]
            if let pythonPath = pythonCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
                proc.executableURL = URL(fileURLWithPath: pythonPath)
                proc.arguments = [scriptPath] + arguments
            } else {
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = ["python3", scriptPath] + arguments
            }

            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                // Keep UI responsive even if launching python3 fails
            }

            DispatchQueue.main.async {
                onComplete?()
                self.loadStatusFile()
            }
        }
    }

    func sendNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

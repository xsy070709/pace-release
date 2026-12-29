import EventKit
import Foundation

#if os(macOS)
  import FlutterMacOS
#else
  import Flutter
#endif

final class PaceCalendar {
  typealias Row = [String: Any]
  private let store = EKEventStore()
  private let queue = DispatchQueue(label: "pace.eventkit")
  private enum Problem: Error { case permission, changed, invalid, uncertain }

  static func connect(_ messenger: FlutterBinaryMessenger) {
    let bridge = PaceCalendar()
    let channel = FlutterMethodChannel(name: "pace/device_calendar", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, reply in
      if call.method == "permission" || call.method == "writePermission" {
        bridge.authorize(reply)
        return
      }
      if call.method == "access" {
        let full = bridge.granted
        reply(["read": full, "write": full, "zone": TimeZone.current.identifier] as Row)
        return
      }
      let method = call.method
      guard ["calendars", "snapshot", "insert", "update"].contains(method) else {
        // EventKit has no authoritative deletion feed or atomic conditional delete.
        // Do not infer a removal from a bounded snapshot or delete an original.
        reply(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? Row ?? [:]
      bridge.queue.async {
        guard bridge.granted else {
          let code = method == "insert" ? "insert_not_started" : "permission"
          DispatchQueue.main.async {
            reply(FlutterError(code: code, message: "日历权限已变化", details: nil))
          }
          return
        }
        let answer: Any
        do { answer = try bridge.run(method, args) } catch {
          let code = error as? Problem == .permission ? "permission" : "calendar_changed"
          answer = FlutterError(code: code, message: "日历状态变化，请重新读取核对", details: nil)
        }
        DispatchQueue.main.async {
          guard bridge.granted else {
            reply(FlutterError(code: "permission", message: "日历权限已变化", details: nil))
            return
          }
          reply(answer)
        }
      }
    }
  }

  private var granted: Bool {
    let status = EKEventStore.authorizationStatus(for: .event)
    if #available(iOS 17, macOS 14, *) { return status == .fullAccess }
    return status == .authorized
  }
  private func authorize(_ reply: @escaping FlutterResult) {
    if granted {
      reply(true)
      return
    }
    let completion: (Bool, Error?) -> Void = { ok, _ in DispatchQueue.main.async { reply(ok) } }
    if #available(iOS 17, macOS 14, *) {
      store.requestFullAccessToEvents(completion: completion)
    } else {
      store.requestAccess(to: .event, completion: completion)
    }
  }
  private func key(_ c: EKCalendar) -> String {
    "apple:" + c.source.sourceIdentifier + ":" + c.calendarIdentifier
  }
  private var civil: DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    f.timeZone = .current
    f.dateFormat = "yyyy-MM-dd"
    return f
  }
  private func sourceUid(_ e: EKEvent) -> String {
    // Local calendars may return the item ID itself as the external ID.
    // That is not independent evidence for an unattended update.
    let external = e.calendarItemExternalIdentifier ?? ""
    return external == e.calendarItemIdentifier ? "" : external
  }
  private func identity(_ e: EKEvent) -> Row {
    let link = e.url?.absoluteString ?? ""
    return [
      "id": e.calendarItemIdentifier, "sourceUid": sourceUid(e),
      "marker": link.hasPrefix("pace://event/") ? link : "",
      "zone": e.timeZone?.identifier ?? "", "endZone": "",
    ]
  }
  private func row(_ e: EKEvent) -> Row? {
    guard !e.hasRecurrenceRules, !e.isDetached, !e.hasAttendees, e.organizer == nil,
      e.status != .canceled, e.birthdayContactIdentifier == nil,
      let start = e.startDate, let end = e.endDate, start < end,
      let title = e.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    var value = identity(e)
    value["title"] = title
    value["location"] = e.location ?? ""
    value["description"] = e.notes ?? ""
    if e.isAllDay {
      let f = civil
      value["allDay"] = true
      value["start"] = f.string(from: start)
      value["end"] = f.string(from: end)
    } else {
      guard end.timeIntervalSince(start) >= 900 else { return nil }
      for (k, d) in [("start", start), ("end", end)] {
        let ms = d.timeIntervalSince1970 * 1000
        guard ms.truncatingRemainder(dividingBy: 60000) == 0 else { return nil }
        value[k] = Int64(ms)
      }
    }
    return value
  }
  private func dates(_ data: Row) throws -> (Date, Date) {
    func parse(_ field: String) throws -> Date {
      if data["allDay"] as? Bool == true {
        let f = civil
        guard let s = data[field] as? String, let d = f.date(from: s), f.string(from: d) == s else {
          throw Problem.invalid
        }
        return d
      }
      guard let n = data[field] as? NSNumber, n.int64Value % 60000 == 0 else {
        throw Problem.invalid
      }
      return Date(timeIntervalSince1970: n.doubleValue / 1000)
    }
    let a = try parse("start")
    let b = try parse("end")
    guard b.timeIntervalSince(a) >= 900 else { throw Problem.invalid }
    return (a, b)
  }
  private func matches(_ fields: Row, _ actual: Row) -> Bool {
    fields.allSatisfy { k, v in (actual[k] as? NSObject)?.isEqual(v) == true }
  }
  private func run(_ method: String, _ args: Row) throws -> Any {
    guard granted else { throw Problem.permission }
    store.reset()
    let sources = store.calendars(for: .event)
    if method == "calendars" {
      return sources.map { c -> Row in
        [
          "key": key(c), "label": c.source.title + " · " + c.title,
          "writable": c.allowsContentModifications,
        ]
      }.sorted { ($0["label"] as! String) < ($1["label"] as! String) }
    }
    guard let id = args["calendar"] as? String, let c = sources.first(where: { key($0) == id })
    else { throw Problem.changed }
    let calendar = Calendar(identifier: .gregorian)
    let day = calendar.startOfDay(for: Date())
    let from = calendar.date(byAdding: .day, value: -365, to: day)!
    let to = calendar.date(byAdding: .day, value: 731, to: day)!
    func events() -> [EKEvent] {
      store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: [c]))
    }
    if method == "snapshot" {
      let includeDescription = args["includeDescription"] as? Bool ?? false
      var rows = [Row]()
      var skipped = [Row]()
      var precision = 0
      for e in events() {
        if var r = row(e) {
          if !includeDescription { r.removeValue(forKey: "description") }
          rows.append(r)
        } else {
          skipped.append(identity(e))
          if !e.isAllDay
            && [e.startDate, e.endDate].compactMap({ $0 }).contains(where: {
              $0.timeIntervalSince1970.truncatingRemainder(dividingBy: 60) != 0
            })
          {
            precision += 1
          }
        }
      }
      return [
        "events": rows, "skipped": skipped.count, "skippedIdentities": skipped,
        "writeStartMs": Int64(from.timeIntervalSince1970 * 1000),
        "writeEndMs": Int64(to.timeIntervalSince1970 * 1000),
        "skippedPrecision": precision, "removed": [Row](),
      ] as Row
    }
    guard c.allowsContentModifications, let payload = args["event"] as? Row,
      let title = payload["title"] as? String,
      !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      payload["location"] is String,
      payload["description"] == nil || payload["description"] is String
    else { throw Problem.invalid }
    let (a, b) = try dates(payload)
    guard a >= from && b <= to else { throw Problem.invalid }
    let event: EKEvent
    if method == "insert" {
      guard let marker = args["marker"] as? String,
        marker.range(of: "^pace://event/[0-9a-f]{32}$", options: .regularExpression) != nil
      else { throw Problem.invalid }
      let claimed = events().filter { $0.url?.absoluteString == marker }
      if let previous = claimed.first {
        guard claimed.count == 1, let actual = row(previous), matches(payload, actual),
          previous.isAllDay == (payload["allDay"] as? Bool ?? false)
        else { throw Problem.changed }
        return ["id": previous.calendarItemIdentifier]
      }
      event = EKEvent(eventStore: store)
      event.calendar = c
      event.url = URL(string: marker)
    } else if method == "update" {
      guard let rid = args["id"] as? String, !rid.isEmpty, args["previousId"] as? String == rid,
        let before = args["before"] as? Row, let source = before["sourceUid"] as? String,
        let marker = before["marker"] as? String, let local = args["localMarker"] as? String,
        local.range(of: "^pace://event/[0-9a-f]{32}$", options: .regularExpression) != nil,
        marker == local
          || (marker.isEmpty
            && (!source.isEmpty || args["manualOriginalConfirmed"] as? Bool == true)),
        before["start"] != nil, before["end"] != nil,
        ["title", "location", "description", "zone", "endZone"].allSatisfy({ before[$0] is String }
        ),
        payload["description"] is String
      else { throw Problem.changed }
      let claimed = events().filter {
        $0.calendarItemIdentifier == rid || $0.url?.absoluteString == local
          || (!source.isEmpty && sourceUid($0) == source)
      }
      guard claimed.count == 1, claimed[0].calendarItemIdentifier == rid,
        let existing = store.calendarItem(withIdentifier: rid) as? EKEvent,
        key(existing.calendar) == id, let actual = row(existing), matches(before, actual),
        (before["allDay"] as? Bool ?? false) == existing.isAllDay
      else { throw Problem.changed }
      event = existing
    } else {
      throw Problem.invalid
    }
    event.title = title
    event.isAllDay = payload["allDay"] as? Bool ?? false
    if event.isAllDay { event.timeZone = nil }
    event.startDate = a
    event.endDate = b
    if (event.location ?? "") != payload["location"] as? String {
      event.location = payload["location"] as? String
    }
    if let notes = payload["description"] as? String, (event.notes ?? "") != notes {
      event.notes = notes
    }
    guard granted else { throw Problem.permission }
    try store.save(event, span: .thisEvent, commit: true)
    let rid = event.calendarItemIdentifier
    store.reset()
    guard let fresh = store.calendarItem(withIdentifier: rid) as? EKEvent,
      key(fresh.calendar) == id, let actual = row(fresh), matches(payload, actual),
      fresh.isAllDay == (payload["allDay"] as? Bool ?? false),
      method != "insert" || fresh.url?.absoluteString == args["marker"] as? String
    else { throw Problem.uncertain }
    return ["id": rid]
  }
}

#!/usr/bin/env python3
"""Test BatteryGuard history with fixed dates and temporary SQLite fixtures only.

Usage: python3 Tests/test_history.py Sources/main.swift
With no argument, use the adjacent powerlog.swift and aggregates.swift fragments.
"""
from pathlib import Path
from tempfile import TemporaryDirectory
import os
import re
import sqlite3
import subprocess
import sys

HERE = Path(__file__).resolve().parent


def isolate(source):
    blocks = ["import Foundation", "import SQLite3"]
    for name in ("PowerPoint", "HourAmount", "PowerRecords", "PowerLog",
                 "UsageRange", "ChargeSpan", "UsageBucket", "UsageReport"):
        declarations = re.findall(rf"^(?:enum|struct) {name}\b.*?^\}}", source, re.S | re.M)
        if len(declarations) != 1:
            raise ValueError(f"Expected one declaration of {name}")
        blocks.append(declarations[0])
    swift = "\n\n".join(blocks)
    live = '"/private/var/db/powerlog/Library/BatteryLife/CurrentPowerlog.PLSQL"'
    if swift.count(live) != 1:
        raise ValueError("Review PowerLog's database path before running the tests")
    swift = swift.replace(live, "CommandLine.arguments[1]")
    if re.search(r'/(?:private/|var/|Users/|Applications/|usr/|opt/)|\b(?:Process|NSApp\w*|IOKit|'
                 r'Engine|Store|FileManager|UserDefaults|BattControl|CommandRunner|FileHandle)\b', swift):
        raise ValueError("Unexpected external dependencies in isolated history code")
    return swift + "\n" + TESTS


def make_db(path):
    # 2026-12-22 19:30 UTC. Records are inserted out of order deliberately.
    with sqlite3.connect(path) as db:
        db.executescript("""
            CREATE TABLE PLBatteryAgent_EventBackward_Battery(timestamp, Level, IsCharging, Temperature);
            INSERT INTO PLBatteryAgent_EventBackward_Battery VALUES
                (1797967800, 93, 1, 32), (1797966000, 70, 1, 31.5),
                (1797966300, 76, 1, 999), (1797966400, 101, 1, 31),
                (1797966500, 77, NULL, 31), (1797966600, 'bad', 0, 30);
            CREATE TABLE PLBatteryAgent_EventBackward_BatteryUI(timestamp, Level, IsCharging);
            INSERT INTO PLBatteryAgent_EventBackward_BatteryUI VALUES
                (1797966000.1, 69, 1), (1797967200, 85, 0), (1797870600, 12, 0);
            CREATE TABLE PLDisplayAgent_Aggregate_ScreenOn(timestamp, timeInterval, ScreenOn);
            INSERT INTO PLDisplayAgent_Aggregate_ScreenOn VALUES
                (1797965961, 3600, 900), (1797962361, 3600, 3782), (1797958800, 3600, -1),
                (1797955200, 300, 100);
            CREATE TABLE PLBatteryAgent_Aggregate_UILevel(timestamp, timeInterval, Level);
            INSERT INTO PLBatteryAgent_Aggregate_UILevel VALUES
                (1797966000, 3600, 0), (1797962400, 3600, 55), (1797958800, 3600, -1);
        """)
    db.close()


TESTS = r'''
func check(_ condition: Bool, _ name: String, line: Int = #line) {
    guard condition else { print("FAIL line \(line): \(name)"); exit(1) }
}

let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}()
let now = Date(timeIntervalSince1970: 1797967800)
let hour = now.addingTimeInterval(-1800)
let start = hour.addingTimeInterval(-23*3600)
func point(_ seconds: Double, _ level: Int, _ charging: Bool = false, _ temp: Double? = nil) -> PowerPoint {
    PowerPoint(date: hour.addingTimeInterval(seconds), level: level, charging: charging, temperature: temp)
}
func amount(_ hoursAgo: Int, _ value: Double) -> HourAmount {
    HourAmount(date: hour.addingTimeInterval(Double(-3600*hoursAgo)), value: value)
}
func report(_ records: PowerRecords, _ scope: UsageRange = .hours) -> UsageReport {
    UsageReport(records, now: now, scope: scope, calendar: utc)
}

do {
    let r = report(PowerRecords())
    check(r.buckets.count == 24 && r.bars.count == 96, "hour and quarter counts")
    check(r.total.start == start && r.total.end == hour.addingTimeInterval(3600), "wall clock limits")
    check(r.bars.allSatisfy { $0 == nil } && r.spans.isEmpty && r.lastCharge == nil, "no invented samples")
    check(r.total.low == nil && r.total.high == nil && r.total.peakTemperature == nil, "no invented extrema")
    check(r.total.charging == nil && r.total.screen == nil && r.total.drain == nil, "unknown totals")
    print("PASS empty history")
}
do {
    let r = report(PowerRecords(points: [
        point(-82801, 1), point(-82800, 15), point(-1, 40), point(0, 60, false, 34.8),
        point(899.9, 65, false, 33), point(900, 80), point(1800, 85), point(1801, 100, false, 99)
    ]))
    check(r.bars[0] == 15 && r.bars[91] == 40, "window and hour start inclusive")
    check(r.bars[92] == 62.5 && r.bars[93] == 80 && r.bars[94] == 85, "15-minute means")
    check(r.bars[95] == nil && r.total.low == 15 && r.total.high == 85, "future data excluded")
    check(r.total.peakTemperature == 34.8 && r.buckets[22].peakTemperature == nil, "peak temperature")
    check(r.buckets[23].charging == 0 && r.buckets[20].charging == nil, "zero vs unknown charge duration")
    print("PASS hour boundaries, levels and temperature")
}
do {
    let r = report(PowerRecords(screen: [amount(24, 120), amount(2, 4500), amount(1, 0), amount(0, 3500)],
                                drain: [amount(24, 90), amount(2, 56), amount(1, 75), amount(0, 0)]))
    check(r.total.screen == 5400 && r.buckets[23].screen == 1800, "partial hour and screen cap")
    check(r.buckets[22].screen == 0 && r.buckets[20].screen == nil, "zero vs unknown screen time")
    check(r.total.drain == 131 && r.buckets[23].drain == 0 && r.buckets[20].drain == nil, "hourly drain")
    print("PASS screen time and energy usage")
}
do {
    let r = report(PowerRecords(
        screen: [amount(1, 1200), amount(1, 2700), amount(1, 800), amount(0, .nan)],
        drain: [amount(1, 11), amount(1, 19), amount(1, 7), amount(0, -1)]))
    check(r.total.screen == 2700 && r.total.drain == 19, "repeated hourly cumulative snapshots")
    check(r.buckets[23].screen == nil && r.buckets[23].drain == nil, "invalid amounts")
    print("PASS duplicate and invalid totals")
}
do {
    let r = report(PowerRecords(points: [
        point(-1200, 55, true), point(-600, 68, true), point(300, 81, true), point(900, 95),
        point(1050, 93, true), point(1051, 93), point(1500, 91, true), point(1790, 95, true)
    ]))
    check(r.lastCharge?.initial == 55 && r.lastCharge?.final == 95, "last completed charge with a gain")
    check(r.lastCharge?.duration == 2100 && r.spans.last?.finished == false, "completed and ongoing charges")
    check(r.buckets[22].charging == 1200 && r.buckets[23].charging == 1191, "split at hour")
    check(r.total.charging == 2391, "no double counting")
    print("PASS charge sessions spanning buckets")
}
do {
    let r = report(PowerRecords(points: [
        point(-83400, 20, true), point(-82200, 25, true), point(-78500, 80, true), point(-77900, 87)
    ]))
    check(r.spans.count == 2 && r.total.charging == 1200, "exclude sleep and pre-window duration")
    check(r.spans[0].duration == 1200 && r.lastCharge?.duration == 600, "20-minute boundary and long gap")
    print("PASS clipping and sparse data")
}
do {
    let r = report(PowerRecords(screen: [amount(236, 10), amount(235, 1500), amount(20, 250), amount(19, 300)],
                                drain: [amount(236, 51), amount(235, 40), amount(20, 5),
                                        amount(19, 59), amount(18, 70)]), .days)
    check(r.buckets.count == 10 && r.bars.count == 10, "ten calendar days")
    check(r.bars[0] == 40 && r.bars[1] == nil && r.bars[8] == 5 && r.bars[9] == 129, "daily drain may exceed 100%")
    check(r.total.drain == 174 && r.total.screen == 2050 && r.buckets[9].screen == 300, "daily totals")
    print("PASS ten-day calendar alignment")
}
do {
    var cal = utc
    cal.timeZone = TimeZone(identifier: "Europe/London")!
    for (month, day, duration) in [(3, 29, 23), (10, 25, 25)] {
        let date = cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
        let days = UsageRange.days.boundaries(now: date, calendar: cal)
        check(days.count == 11 && days.allSatisfy { cal.component(.hour, from: $0) == 0 }, "local midnights")
        check(days[10].timeIntervalSince(days[9]) == Double(duration*3600), "DST calendar day")
        let hours = UsageRange.hours.boundaries(now: date, calendar: cal)
        check(hours.count == 25 && zip(hours, hours.dropFirst()).allSatisfy { $1.timeIntervalSince($0) == 3600 },
              "24 actual hours across DST")
    }
    print("PASS daylight saving transitions")
}
do {
    let rows = PowerLog.read(from: hour.addingTimeInterval(-30*3600), to: now)
    if CommandLine.arguments[2] == "missing" {
        check(rows.points.isEmpty && rows.screen.isEmpty && rows.drain.isEmpty, "missing database")
        print("PASS missing database")
    } else if CommandLine.arguments[2] == "partial" {
        check(rows.points.map(\.level) == [12, 69, 85] && rows.screen.isEmpty && rows.drain.count == 2,
              "queries independent with missing tables")
        print("PASS partial database")
    } else {
        check(rows.points.map(\.level) == [12, 70, 76, 85], "read-only sources sorted, merged and validated")
        check(rows.points[1].temperature == 31.5 && rows.points[2].temperature == nil, "temperature validation")
        check(rows.screen.map(\.value) == [3600, 900] && rows.screen.last?.date == hour, "screen unit and alignment")
        check(rows.drain.map(\.value) == [55, 0], "hourly energy validation")
        print("PASS read-only sample database")
    }
}
'''


def main():
    source = (Path(sys.argv[1]).read_text() if len(sys.argv) > 1 else
              "\n".join((HERE / f).read_text() for f in ("powerlog.swift", "aggregates.swift")))
    with TemporaryDirectory(prefix="battery-history-") as tmp:
        folder = Path(tmp).resolve()  # SQLITE_OPEN_NOFOLLOW also checks ancestor symlinks.
        harness, app, db = folder / "test.swift", folder / "test", folder / "sample.sqlite"
        harness.write_text(isolate(source))
        subprocess.run(["swiftc", "-swift-version", "6", "-warnings-as-errors", "-module-cache-path",
                        os.getenv("SWIFT_MODULE_CACHE_PATH", str(folder / "modules")), str(harness), "-o", str(app)], check=True)

        def run(mode):
            result = subprocess.run([str(app), str(db), mode], env={**os.environ, "TZ": "UTC"},
                                    capture_output=True, text=True, timeout=15)
            lines = result.stdout.strip().splitlines()
            if result.returncode or mode == "missing":
                print(result.stdout, result.stderr, sep="", end="")
            elif lines:
                print(lines[-1])
            result.check_returncode()

        run("missing")
        if db.exists():
            raise RuntimeError("Read-only query created a database")
        make_db(db)
        run("full")
        with sqlite3.connect(db) as connection:
            connection.executescript("DROP TABLE PLBatteryAgent_EventBackward_Battery;"
                                     "DROP TABLE PLDisplayAgent_Aggregate_ScreenOn;")
        connection.close()
        run("partial")


if __name__ == "__main__":
    main()

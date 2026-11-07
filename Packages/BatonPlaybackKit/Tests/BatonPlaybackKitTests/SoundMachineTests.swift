import Accelerate
import AVFoundation
import Foundation
import XCTest
@testable import BatonPlaybackKit

/// The Sound Machine's rules: when a run ends, how it
/// fades, what is remembered and saved, and how the player gives way to an alarm.
@MainActor
final class SoundMachineTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func freshDefaults() -> UserDefaults {
        let name = "SoundMachineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // MARK: End rules

    func testPresetsAreTheSleepTimersList() {
        XCTAssertEqual(SoundMachineEndRule.presets, SleepTimerOptions.minutes.map { .minutes($0) })
    }

    func testMinutesEndThatLongAfterTheStart() {
        let start = date("2026-11-04T22:00:00Z")
        XCTAssertEqual(SoundMachineEndRule.minutes(45).end(from: start, nextAlarm: nil, calendar: utc),
                       date("2026-11-04T22:45:00Z"))
    }

    func testUntilATimeCrossesMidnight() {
        let start = date("2026-11-04T23:30:00Z")
        XCTAssertEqual(SoundMachineEndRule.untilTime(hour: 6, minute: 30).end(from: start, nextAlarm: nil, calendar: utc),
                       date("2026-11-05T06:30:00Z"))
    }

    func testUntilATimeIsAtLeastAMinuteAhead() {
        let start = date("2026-11-04T06:29:30Z")
        XCTAssertEqual(SoundMachineEndRule.untilTime(hour: 6, minute: 30).end(from: start, nextAlarm: nil, calendar: utc),
                       date("2026-11-05T06:30:00Z"))
    }

    func testUntilATimeKeepsTheWallClockAcrossADSTChange() {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        // Clocks go back at 2:00 on 2026-11-01; 7:00 that morning is 12:00 UTC.
        let start = date("2026-11-01T03:00:00Z") // 23:00 the evening before, EDT
        XCTAssertEqual(SoundMachineEndRule.untilTime(hour: 7, minute: 0).end(from: start, nextAlarm: nil, calendar: newYork),
                       date("2026-11-01T12:00:00Z"))
    }

    func testUntilAlarmUsesTheAlarmAndOtherwiseAnHour() {
        let start = date("2026-11-04T22:00:00Z")
        let alarm = date("2026-11-05T06:30:00Z")
        XCTAssertEqual(SoundMachineEndRule.untilAlarm.end(from: start, nextAlarm: alarm, calendar: utc), alarm)
        XCTAssertEqual(SoundMachineEndRule.untilAlarm.end(from: start, nextAlarm: nil, calendar: utc),
                       date("2026-11-04T23:00:00Z"))
    }

    func testKeepPlayingHasNoEnd() {
        XCTAssertNil(SoundMachineEndRule.keepPlaying.end(from: Date(), nextAlarm: nil, calendar: utc))
    }

    // MARK: Titles

    func testTitleNamesTwoLayersThenCountsTheRest() {
        let layers = [SoundMachineSound.rain, .brown, .wind, .fan].map { SoundMachineLayer(sound: $0) }
        XCTAssertEqual(SoundMachinePlan.title(Array(layers.prefix(1)), mixName: nil), "Rain")
        XCTAssertEqual(SoundMachinePlan.title(Array(layers.prefix(2)), mixName: nil), "Rain + Brown")
        XCTAssertEqual(SoundMachinePlan.title(layers, mixName: nil), "Rain + Brown + 2")
        XCTAssertEqual(SoundMachinePlan.title(layers, mixName: "Storm"), "Storm")
    }

    func testRemainingReadsMinutesHoursOrOn() {
        let now = date("2026-11-04T22:00:00Z")
        XCTAssertEqual(SoundMachinePlan.remaining(until: nil, now: now, calendar: utc), "on")
        XCTAssertEqual(SoundMachinePlan.remaining(until: now.addingTimeInterval(41 * 60 + 5), now: now, calendar: utc), "42 min")
        XCTAssertEqual(SoundMachinePlan.remaining(until: now.addingTimeInterval(90 * 60), now: now, calendar: utc), "1:30")
        XCTAssertEqual(SoundMachinePlan.remaining(until: now.addingTimeInterval(30), now: now, calendar: utc), "30s")
        XCTAssertTrue(SoundMachinePlan.remaining(until: date("2026-11-05T06:30:00Z"), now: now, calendar: utc).hasPrefix("until "))
    }

    func testPlayableDropsWhatThisBuildLacksAndKeepsFour() {
        let available = Set(SoundMachineSound.allCases).subtracting([.rain])
        XCTAssertEqual(SoundMachinePlan.playable([SoundMachineLayer(sound: .rain)], available: available).map(\.sound), [.pink])
        let many = SoundMachineSound.allCases.map { SoundMachineLayer(sound: $0) }
        XCTAssertEqual(SoundMachinePlan.playable(many, available: Set(SoundMachineSound.allCases)).count, 4)
    }

    // MARK: Envelope

    func testFadesInOverTenSecondsAndOutOverTheLastMinute() {
        let start = date("2026-11-04T22:00:00Z")
        let end = start.addingTimeInterval(3600)
        var envelope = SoundMachineEnvelope(startedAt: start, plannedEnd: end)
        XCTAssertEqual(envelope.fadeIn, 10)
        XCTAssertEqual(envelope.level(at: start, end: end), 0, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: start.addingTimeInterval(5), end: end), 0.5, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: start.addingTimeInterval(600), end: end), 1, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: end.addingTimeInterval(-60), end: end), 1, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: end.addingTimeInterval(-30), end: end), 0.5, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: end, end: end), 0, accuracy: 0.001)
    }

    func testShortRunsShortenTheFades() {
        let start = date("2026-11-04T22:00:00Z")
        let end = start.addingTimeInterval(40)
        let envelope = SoundMachineEnvelope(startedAt: start, plannedEnd: end)
        XCTAssertEqual(envelope.fadeIn, 10)
        XCTAssertEqual(envelope.fadeOutLength(to: end), 20)
        let tiny = SoundMachineEnvelope(startedAt: start, plannedEnd: start.addingTimeInterval(20))
        XCTAssertEqual(tiny.fadeIn, 5)
    }

    func testASoonerEndCarriesTheFadeOnFromWhereItIs() {
        let start = date("2026-11-04T22:00:00Z")
        let end = start.addingTimeInterval(3600)
        var envelope = SoundMachineEnvelope(startedAt: start, plannedEnd: end)
        _ = envelope.level(at: end.addingTimeInterval(-60), end: end)
        let halfway = envelope.level(at: end.addingTimeInterval(-30), end: end)
        XCTAssertEqual(halfway, 0.5, accuracy: 0.001)
        // ✕ now: two seconds from half to nothing, no jump.
        let stopAt = end.addingTimeInterval(-28)
        XCTAssertEqual(envelope.level(at: end.addingTimeInterval(-30), end: stopAt), 0.5, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: end.addingTimeInterval(-29), end: stopAt), 0.25, accuracy: 0.001)
        XCTAssertEqual(envelope.level(at: stopAt, end: stopAt), 0, accuracy: 0.001)
    }

    func testAnEndMovedFarAwayLeavesTheFadeAndRisesAgain() {
        let start = date("2026-11-04T22:00:00Z")
        let end = start.addingTimeInterval(3600)
        var envelope = SoundMachineEnvelope(startedAt: start, plannedEnd: end)
        _ = envelope.level(at: end.addingTimeInterval(-60), end: end)
        XCTAssertEqual(envelope.level(at: end.addingTimeInterval(-30), end: end), 0.5, accuracy: 0.001)
        let later = end.addingTimeInterval(3600)
        XCTAssertEqual(envelope.level(at: end.addingTimeInterval(-29), end: later), 1, accuracy: 0.001)
    }

    // MARK: Store

    func testRemembersAcrossInstances() {
        let defaults = freshDefaults()
        let store = SoundMachineStore(defaults: defaults)
        XCTAssertEqual(store.layers.map(\.sound), [.pink])
        XCTAssertEqual(store.masterVolume, 0.3)
        XCTAssertEqual(store.rule, .minutes(60))
        store.remember(layers: [SoundMachineLayer(sound: .brown, volume: 0.7, tone: -0.4)])
        store.remember(masterVolume: 0.2)
        store.remember(rule: .untilAlarm)
        let again = SoundMachineStore(defaults: defaults)
        XCTAssertEqual(again.layers.map(\.sound), [.brown])
        XCTAssertEqual(again.layers.first?.tone ?? 0, -0.4, accuracy: 0.0001)
        XCTAssertEqual(again.masterVolume, 0.2)
        XCTAssertEqual(again.rule, .untilAlarm)
    }

    func testMixesNeedANameAreUniqueAndStopAtTwenty() {
        let store = SoundMachineStore(defaults: freshDefaults())
        let layers = [SoundMachineLayer(sound: .rain), SoundMachineLayer(sound: .brown)]
        XCTAssertEqual(store.saveMix(name: "   ", layers: layers), .emptyName)
        guard case .saved(let storm) = store.saveMix(name: " Storm ", layers: layers) else { return XCTFail("not saved") }
        XCTAssertEqual(storm.name, "Storm")
        XCTAssertEqual(store.saveMix(name: "storm", layers: layers), .nameTaken(storm))
        XCTAssertNotNil(store.replaceMix(id: storm.id, layers: [SoundMachineLayer(sound: .wind)]))
        XCTAssertEqual(store.mixes.first?.layers.map(\.sound), [.wind])
        for index in 1 ..< SoundMachinePlan.maxMixes {
            _ = store.saveMix(name: "Mix \(index)", layers: layers)
        }
        XCTAssertEqual(store.mixes.count, 20)
        XCTAssertEqual(store.saveMix(name: "One more", layers: layers), .full)
        XCTAssertFalse(store.renameMix(id: storm.id, to: "Mix 1"))
        XCTAssertTrue(store.renameMix(id: storm.id, to: "Night"))
        store.deleteMix(id: storm.id)
        XCTAssertNil(store.mix(named: "Night"))
    }

    // MARK: Player

    private final class FakeOutput: SoundMachineOutput {
        var availableSounds: Set<SoundMachineSound> = Set(SoundMachineSound.allCases)
        var running = false
        var starts = 0
        var layers: [SoundMachineLayer] = []
        var gain: Double = 0
        func start() throws { running = true; starts += 1 }
        func stop() { running = false }
        func apply(layers: [SoundMachineLayer]) { self.layers = layers }
        func setMasterGain(_ gain: Double) { self.gain = gain }
    }

    private final class Clock {
        var now: Date
        var alarm: Date?
        var timer: Date?
        /// When set, an alarm that repeats daily at `alarm`'s time: asked after it, it answers
        /// with the next day's, as `BatonAlarm.nextFire(after:)` does.
        var alarmRepeatsDaily = false
        init(_ now: Date) { self.now = now }

        func nextAlarm(after date: Date) -> Date? {
            guard var alarm else { return nil }
            while alarmRepeatsDaily && alarm <= date { alarm = alarm.addingTimeInterval(86_400) }
            return alarm > date || !alarmRepeatsDaily ? alarm : nil
        }
    }

    private func makePlayer(start: Date, alarm: Date? = nil, timer: Date? = nil,
                            available: Set<SoundMachineSound> = Set(SoundMachineSound.allCases)) -> (SoundMachinePlayer, FakeOutput, Clock) {
        let output = FakeOutput()
        output.availableSounds = available
        let clock = Clock(start)
        clock.alarm = alarm
        clock.timer = timer
        let player = SoundMachinePlayer(store: SoundMachineStore(defaults: freshDefaults()))
        player.output = output
        player.now = { clock.now }
        player.calendar = { [utc] in utc }
        player.nextAlarm = { clock.nextAlarm(after: $0) }
        player.nextAlarmOrTimer = { date in [clock.nextAlarm(after: date), clock.timer].compactMap { $0 }.min() }
        return (player, output, clock)
    }

    func testStartPlaysTheLayersAndFadesUpToTheMasterVolume() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(layers: [SoundMachineLayer(sound: .rain), SoundMachineLayer(sound: .brown)], rule: .minutes(30))
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(output.running)
        XCTAssertEqual(output.layers.map(\.sound), [.rain, .brown])
        XCTAssertEqual(output.gain, 0, accuracy: 0.0001)
        XCTAssertEqual(player.endsAt, date("2026-11-04T22:30:00Z"))
        clock.now = start.addingTimeInterval(20)
        player.tick()
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001)
        player.stopNow()
    }

    func testItEndsOnTimeAndStops() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(layers: [SoundMachineLayer(sound: .pink)], rule: .minutes(15))
        clock.now = start.addingTimeInterval(15 * 60)
        player.tick()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.running)
    }

    func testItGivesWayToAnAlarmOrTimerWhateverItsDuration() {
        let start = date("2026-11-04T22:00:00Z")
        let timer = start.addingTimeInterval(20 * 60)
        let (player, _, _) = makePlayer(start: start, timer: timer)
        player.start(layers: [SoundMachineLayer(sound: .pink)], rule: .keepPlaying)
        XCTAssertEqual(player.endsAt, timer)
        player.stopNow()
    }

    func testUntilAlarmFollowsTheAlarmAndFallsBackToAnHourWhenItGoes() {
        let start = date("2026-11-04T22:00:00Z")
        let alarm = date("2026-11-05T06:30:00Z")
        let (player, _, clock) = makePlayer(start: start, alarm: alarm)
        player.start(layers: [SoundMachineLayer(sound: .brown)], rule: .untilAlarm)
        XCTAssertEqual(player.endsAt, alarm)
        let moved = date("2026-11-05T07:00:00Z")
        clock.alarm = moved
        player.tick()
        XCTAssertEqual(player.endsAt, moved)
        clock.now = start.addingTimeInterval(600)
        clock.alarm = nil
        player.tick()
        XCTAssertTrue(player.alarmFellAway)
        XCTAssertEqual(player.endsAt, clock.now.addingTimeInterval(3600))
        player.stopNow()
    }

    func testUntilAlarmWithNoAlarmRunsAnHourAndIsStillRemembered() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, _, _) = makePlayer(start: start)
        player.start(layers: [SoundMachineLayer(sound: .brown)], rule: .untilAlarm)
        XCTAssertEqual(player.endsAt, start.addingTimeInterval(3600))
        XCTAssertFalse(player.alarmFellAway)
        XCTAssertEqual(player.store.rule, .untilAlarm)
        player.stopNow()
    }

    /// An internal task review: once an alarm's time passes, "the next alarm" is tomorrow's. The
    /// machine must still stop at the time it faded out for, not rise again and play on.
    func testItStopsAtTheAlarmEvenThoughTheNextAlarmIsThenTomorrow() {
        let start = date("2026-11-04T22:00:00Z")
        let alarm = date("2026-11-05T07:00:00Z")
        let (player, output, clock) = makePlayer(start: start, alarm: alarm)
        clock.alarmRepeatsDaily = true
        player.start(layers: [SoundMachineLayer(sound: .rain)], rule: .minutes(180 * 4))
        XCTAssertEqual(player.endsAt, alarm)
        clock.now = alarm.addingTimeInterval(-60)
        player.tick() // the minute's fade begins
        clock.now = alarm.addingTimeInterval(-0.02)
        player.tick()
        XCTAssertTrue(player.isPlaying, "still fading out just before the alarm")
        XCTAssertLessThan(output.gain, 0.01)
        clock.now = alarm.addingTimeInterval(0.03)
        player.tick()
        XCTAssertFalse(player.isPlaying, "stopped at the alarm")
        XCTAssertFalse(output.running)
    }

    /// The same for "Until my alarm": it ends at the alarm, not at tomorrow's.
    func testUntilMyAlarmEndsAtTheAlarmNotTomorrows() {
        let start = date("2026-11-04T22:00:00Z")
        let alarm = date("2026-11-05T07:00:00Z")
        let (player, _, clock) = makePlayer(start: start, alarm: alarm)
        clock.alarmRepeatsDaily = true
        player.start(layers: [SoundMachineLayer(sound: .brown)], rule: .untilAlarm)
        clock.now = alarm.addingTimeInterval(-0.5)
        player.tick()
        clock.now = alarm.addingTimeInterval(0.5)
        player.tick()
        XCTAssertFalse(player.isPlaying)
    }

    /// An internal task review: a start during a call (Siri playing Rain over a mix) must not
    /// leave the output stopped once the call ends.
    func testAStartDuringACallPlaysTheNewSoundWhenTheCallEnds() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(60))
        player.suspend()
        XCTAssertFalse(output.running)
        clock.now = start.addingTimeInterval(30)
        player.start(sound: .rain, rule: .minutes(60))
        XCTAssertFalse(output.running, "nothing plays during the call")
        player.resumeAfterSuspension()
        XCTAssertTrue(output.running, "the output starts again after the call")
        XCTAssertEqual(output.layers.map(\.sound), [.rain])
        XCTAssertGreaterThan(output.gain, 0)
        player.stopNow()
    }

    /// An internal task review: choosing another sound while one plays keeps the level and lets
    /// the layers crossfade, rather than cutting to silence and fading in again.
    func testReplacingWhatPlaysKeepsTheLevel() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(60))
        clock.now = start.addingTimeInterval(120)
        player.tick()
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001)
        player.start(sound: .rain, rule: .minutes(60))
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001, "no drop to silence")
        player.stopNow()
    }

    /// An internal task review: a replacement half way through the ten-second fade in starts at
    /// the half level it found and rises to full over two seconds, no jump to full.
    func testReplacingDuringTheFadeInStartsFromTheLevelThenAndRisesOverTwoSeconds() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(60))
        clock.now = start.addingTimeInterval(5)
        player.tick()
        XCTAssertEqual(output.gain, 0.15, accuracy: 0.0001, "half of the 30% master")
        player.start(sound: .rain, rule: .minutes(60))
        XCTAssertEqual(output.gain, 0.15, accuracy: 0.0001, "no jump up")
        clock.now = start.addingTimeInterval(6)
        player.tick()
        XCTAssertEqual(output.gain, 0.225, accuracy: 0.0001, "half way from half to full")
        clock.now = start.addingTimeInterval(7)
        player.tick()
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001)
        player.stopNow()
    }

    /// The same half way through the last minute's fade out: the new run, an hour long, rises
    /// from half to full over two seconds.
    func testReplacingDuringTheFadeOutStartsFromTheLevelThenAndRisesOverTwoSeconds() {
        let start = date("2026-11-04T22:00:00Z")
        let end = start.addingTimeInterval(3600)
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(60))
        clock.now = end.addingTimeInterval(-60)
        player.tick() // the minute's fade begins
        clock.now = end.addingTimeInterval(-30)
        player.tick()
        XCTAssertEqual(output.gain, 0.15, accuracy: 0.0001)
        player.start(sound: .rain, rule: .minutes(60))
        XCTAssertEqual(output.gain, 0.15, accuracy: 0.0001, "no jump up")
        clock.now = end.addingTimeInterval(-29)
        player.tick()
        XCTAssertEqual(output.gain, 0.225, accuracy: 0.0001)
        clock.now = end.addingTimeInterval(-28)
        player.tick()
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001)
        clock.now = end.addingTimeInterval(1)
        player.tick()
        XCTAssertTrue(player.isPlaying, "the new run's hour, not the old end")
        player.stopNow()
    }

    /// And half way through ✕'s two-second fade: the new sound plays on, rising from half.
    func testReplacingDuringTheStopFadeStartsFromTheLevelThenAndPlaysOn() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(60))
        clock.now = start.addingTimeInterval(100)
        player.tick()
        player.stop()
        clock.now = start.addingTimeInterval(101)
        player.tick()
        XCTAssertEqual(output.gain, 0.15, accuracy: 0.0001)
        player.start(sound: .rain, rule: .minutes(60))
        XCTAssertEqual(output.gain, 0.15, accuracy: 0.0001, "no jump up")
        clock.now = start.addingTimeInterval(102)
        player.tick()
        XCTAssertTrue(player.isPlaying, "the stop that was fading no longer applies")
        XCTAssertEqual(output.gain, 0.225, accuracy: 0.0001)
        clock.now = start.addingTimeInterval(103)
        player.tick()
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001)
        player.stopNow()
    }

    /// Replacing at full level stays at full level through the two seconds after, no dip.
    func testReplacingAtFullLevelNeverDips() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(60))
        clock.now = start.addingTimeInterval(120)
        player.tick()
        player.start(sound: .rain, rule: .minutes(60))
        for second in [0.0, 0.5, 1, 1.5, 2, 10] {
            clock.now = start.addingTimeInterval(120 + second)
            player.tick()
            XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001, "at \(second) s")
        }
        player.stopNow()
    }

    func testStopFadesForTwoSeconds() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(layers: [SoundMachineLayer(sound: .pink)], rule: .minutes(60))
        clock.now = start.addingTimeInterval(100)
        player.tick()
        player.stop()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.endsAt, clock.now.addingTimeInterval(2))
        clock.now = clock.now.addingTimeInterval(1)
        player.tick()
        XCTAssertEqual(output.gain, 0.15, accuracy: 0.001)
        clock.now = clock.now.addingTimeInterval(1)
        player.tick()
        XCTAssertFalse(player.isPlaying)
    }

    func testMixEditsKeepFourAndClearTheMixName() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start)
        player.start(mix: SoundMachineMix(name: "Storm", layers: [SoundMachineLayer(sound: .rain)]))
        XCTAssertEqual(player.title, "Storm")
        for sound in [SoundMachineSound.brown, .wind, .fan, .ocean] { player.addLayer(sound) }
        XCTAssertEqual(player.layers.map(\.sound), [.rain, .brown, .wind, .fan])
        XCTAssertEqual(output.layers.count, 4)
        XCTAssertNil(player.mixName)
        let wind = player.layers[2].id
        player.swap(layer: wind, to: .stream)
        XCTAssertEqual(output.layers.map(\.sound), [.rain, .brown, .stream, .fan])
        XCTAssertEqual(output.layers[2].id, wind, "a swap keeps the layer, so the engine crossfades it")
        player.setTone(0.5, layer: player.layers[0].id)
        XCTAssertEqual(player.layers[0].tone, 0.5, "every sound has Tone, rain included")
        player.setTone(0.5, layer: player.layers[1].id)
        XCTAssertEqual(player.layers[1].tone, 0.5)
        player.stopNow()
    }

    // MARK: Tap switches, Add to Mix, one Noise

    /// Pink plays for half an hour; ten minutes in a tap on Rain plays Rain instead. The same
    /// layer takes the new sound, so the engine crossfades it, the output is not restarted, the
    /// level stays at full and the run still ends at 22:30. A second tap on Rain does nothing.
    func testATapSwitchesWhatPlaysKeepingTheTimeLeftAndTheLayer() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(30))
        let layer = player.layers[0].id
        clock.now = start.addingTimeInterval(600)
        player.tick()
        player.choose(.rain)
        XCTAssertEqual(output.layers.map(\.sound), [.rain])
        XCTAssertEqual(output.layers[0].id, layer, "the same layer, so the engine crossfades it")
        XCTAssertEqual(output.layers[0].volume, 1, "the layer keeps its volume")
        XCTAssertEqual(output.starts, 1)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.endsAt, date("2026-11-04T22:30:00Z"), "the time left stays")
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001)
        XCTAssertEqual(player.store.layers.map(\.sound), [.rain], "remembered for next time")
        player.choose(.rain)
        XCTAssertEqual(player.layers.map(\.id), [layer])
        XCTAssertEqual(player.endsAt, date("2026-11-04T22:30:00Z"))
        player.stopNow()
    }

    /// With nothing playing a tap only chooses: Rain becomes the one sound Start plays, and
    /// Start then plays it for the remembered hour.
    func testATapWithNothingPlayingChoosesWhatStartPlays() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start)
        XCTAssertEqual(player.layers.map(\.sound), [.pink])
        player.choose(.rain)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.running)
        XCTAssertEqual(output.layers, [], "nothing goes to the output before Start")
        XCTAssertEqual(player.layers.map(\.sound), [.rain])
        XCTAssertEqual(player.store.layers.map(\.sound), [.rain])
        player.start(layers: player.layers, rule: player.store.rule)
        XCTAssertEqual(output.layers.map(\.sound), [.rain])
        XCTAssertEqual(player.endsAt, date("2026-11-04T23:00:00Z"))
        player.stopNow()
    }

    /// Rain, Brown at 70% and Wind play as a mix. A tap on Brown, five minutes in, keeps Brown's
    /// own layer, at full volume as `start(sound:)` plays one sound, and lets the other two go; a
    /// tap on Fan while the saved mix Storm plays keeps the first layer and makes it Fan. Either
    /// way the run keeps its end, 23:00.
    func testATapOnAMixPlaysThatOneSound() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        let brown = SoundMachineLayer(sound: .brown, volume: 0.7)
        player.start(layers: [SoundMachineLayer(sound: .rain), brown, SoundMachineLayer(sound: .wind)], rule: .minutes(60))
        clock.now = start.addingTimeInterval(300)
        player.tick()
        player.choose(.brown)
        XCTAssertEqual(output.layers.map(\.id), [brown.id])
        XCTAssertEqual(output.layers[0].volume, 1, accuracy: 0.0001, "one sound alone plays at full, not at its mix level")
        XCTAssertEqual(player.endsAt, date("2026-11-04T23:00:00Z"))

        let rain = SoundMachineLayer(sound: .rain)
        player.start(mix: SoundMachineMix(name: "Storm", layers: [rain, SoundMachineLayer(sound: .ocean)]), rule: .minutes(60))
        XCTAssertEqual(player.title, "Storm")
        XCTAssertEqual(player.endsAt, date("2026-11-04T23:05:00Z"), "a new start, a new hour")
        clock.now = start.addingTimeInterval(400)
        player.choose(.fan)
        XCTAssertEqual(output.layers.map(\.sound), [.fan])
        XCTAssertEqual(output.layers[0].id, rain.id)
        XCTAssertNil(player.mixName, "no longer the saved mix")
        XCTAssertEqual(player.title, "Fan")
        XCTAssertEqual(player.endsAt, date("2026-11-04T23:05:00Z"))
        XCTAssertEqual(output.starts, 1)
        player.stopNow()
    }

    /// Each sound comes back with its own Tone: Rain set darker (−0.6), Pink never touched (0),
    /// then Pink brighter (0.4); back and forth, each keeps its own.
    func testATapComesBackWithTheSoundsOwnTone() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start)
        player.start(sound: .rain, rule: .minutes(60))
        player.setTone(-0.6, layer: player.layers[0].id)
        player.choose(.pink)
        XCTAssertEqual(output.layers[0].tone, 0, accuracy: 0.0001)
        player.setTone(0.4, layer: player.layers[0].id)
        player.choose(.rain)
        XCTAssertEqual(output.layers[0].tone, -0.6, accuracy: 0.0001)
        player.choose(.pink)
        XCTAssertEqual(output.layers[0].tone, 0.4, accuracy: 0.0001)
        player.stopNow()
    }

    /// Add to Mix offers what is not in yet, Noise once, and nothing past four layers. Noise
    /// joins in the colour last used, Pink at first, at half volume.
    func testAddToMixOffersNoiseOnceAndStopsAtFour() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start)
        player.start(sound: .rain, rule: .minutes(60))
        XCTAssertEqual(player.choicesToAdd, [.noise, .sound(.fan), .sound(.hairdryer), .sound(.dryer), .sound(.tent),
                                             .sound(.thunder), .sound(.ocean), .sound(.lake), .sound(.cave),
                                             .sound(.underwater), .sound(.stream), .sound(.waterfall), .sound(.shower),
                                             .sound(.fireplace), .sound(.forest), .sound(.frogs), .sound(.crickets),
                                             .sound(.summernight), .sound(.wind), .sound(.snowstorm), .sound(.chimes),
                                             .sound(.clock), .sound(.purr), .sound(.train), .sound(.intercity),
                                             .sound(.airplane)])
        player.addLayer(.noise)
        XCTAssertEqual(output.layers.map(\.sound), [.rain, .pink])
        XCTAssertEqual(output.layers[1].volume, 0.5, accuracy: 0.0001)
        XCTAssertFalse(player.choicesToAdd.contains(.noise))
        player.addLayer(.noise)
        XCTAssertEqual(player.layers.count, 2, "one noise layer from Add to Mix")
        player.addLayer(.sound(.fan))
        player.addLayer(.sound(.wind))
        XCTAssertEqual(output.layers.map(\.sound), [.rain, .pink, .fan, .wind])
        XCTAssertEqual(player.choicesToAdd, [])
        player.addLayer(.sound(.ocean))
        XCTAssertEqual(output.layers.count, 4)
        player.stopNow()
    }

    /// The Noise tile plays the colour last used: Pink at first, then Brown once the colour
    /// control chose it. While a noise colour plays alone, or is in the mix, Noise keeps it.
    func testTheNoiseTilePlaysTheLastColour() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start)
        player.start(sound: .rain, rule: .minutes(60))
        player.choose(.noise)
        XCTAssertEqual(output.layers.map(\.sound), [.pink], "Pink at first")
        let noise = player.layers[0].id
        player.setNoiseColor(.brown, layer: noise)
        XCTAssertEqual(player.noiseColor, .brown)
        player.choose(.noise)
        XCTAssertEqual(output.layers.map(\.sound), [.brown], "Noise while Brown plays alone is a no-op")
        XCTAssertEqual(output.layers[0].id, noise)
        player.choose(.sound(.fan))
        XCTAssertEqual(output.layers.map(\.sound), [.fan])
        player.choose(.noise)
        XCTAssertEqual(output.layers.map(\.sound), [.brown], "the colour last used")

        player.start(layers: [SoundMachineLayer(sound: .rain), SoundMachineLayer(sound: .white)], rule: .minutes(60))
        player.choose(.noise)
        XCTAssertEqual(output.layers.map(\.sound), [.white], "the mix's own noise")
        XCTAssertEqual(player.noiseColor, .white)

        player.stopNow()
        player.start(choice: .sound(.ocean))
        player.start(choice: .noise)
        XCTAssertEqual(output.layers.map(\.sound), [.white], "a menu's Noise is the colour last used too")
        player.stopNow()
    }

    /// White / Pink / Brown in a noise layer's row swaps that layer, crossfading, keeping the
    /// time left. It leaves a layer that is not noise alone, and will not make two layers the
    /// same colour (an older saved mix can hold White and Brown).
    func testTheColourControlSwapsTheNoiseLayer() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        let rain = SoundMachineLayer(sound: .rain)
        let pink = SoundMachineLayer(sound: .pink, tone: -0.2)
        player.start(layers: [rain, pink], rule: .minutes(60))
        clock.now = start.addingTimeInterval(900)
        player.tick()
        player.setNoiseColor(.white, layer: pink.id)
        XCTAssertEqual(output.layers.map(\.sound), [.rain, .white])
        XCTAssertEqual(output.layers[1].id, pink.id)
        XCTAssertEqual(output.layers[1].tone, 0, accuracy: 0.0001, "White's own Tone, never set, not Pink's")
        player.setTone(0.5, layer: pink.id)
        player.setNoiseColor(.pink, layer: pink.id)
        XCTAssertEqual(output.layers[1].tone, -0.2, accuracy: 0.0001, "back to Pink, with Pink's Tone")
        player.setNoiseColor(.white, layer: pink.id)
        XCTAssertEqual(output.layers[1].tone, 0.5, accuracy: 0.0001, "and White keeps the Tone it was given")
        XCTAssertEqual(player.endsAt, date("2026-11-04T23:00:00Z"))
        XCTAssertEqual(output.starts, 1)
        XCTAssertEqual(player.noiseColor, .white)
        player.setNoiseColor(.brown, layer: rain.id)
        XCTAssertEqual(output.layers.map(\.sound), [.rain, .white], "Rain is not a noise")

        let white = SoundMachineLayer(sound: .white)
        player.start(layers: [white, SoundMachineLayer(sound: .brown)], rule: .minutes(60))
        player.setNoiseColor(.brown, layer: white.id)
        XCTAssertEqual(output.layers.map(\.sound), [.white, .brown])
        XCTAssertEqual(player.noiseColor, .white, "a refused colour is not remembered")
        player.stopNow()
    }

    /// The owner keeps the grid's last row full (2026-11-05): with every loop
    /// bundled, the tiles fill whole rows of three. A new sound comes with two more, or one
    /// leaves.
    func testTheFullGridEndsOnAFullRow() {
        let tiles = SoundMachineChoice.all(available: Set(SoundMachineSound.allCases)).count
        XCTAssertEqual(tiles, 27)
        XCTAssertEqual(tiles % 3, 0, "the last row of three is full")
    }

    /// The grid's choices: one Noise, then the other sounds in order; none for what is missing.
    func testTheChoicesShowNoiseOnce() {
        XCTAssertEqual(SoundMachineChoice.all(available: Set(SoundMachineSound.allCases)),
                       [.noise, .sound(.fan), .sound(.hairdryer), .sound(.dryer), .sound(.rain), .sound(.tent),
                        .sound(.thunder), .sound(.ocean), .sound(.lake), .sound(.cave), .sound(.underwater),
                        .sound(.stream), .sound(.waterfall), .sound(.shower), .sound(.fireplace), .sound(.forest),
                        .sound(.frogs), .sound(.crickets), .sound(.summernight), .sound(.wind), .sound(.snowstorm),
                        .sound(.chimes), .sound(.clock), .sound(.purr), .sound(.train), .sound(.intercity),
                        .sound(.airplane)])
        XCTAssertEqual(SoundMachineChoice.all(available: [.brown, .rain]), [.noise, .sound(.rain)])
        XCTAssertEqual(SoundMachineChoice.all(available: [.fan]), [.sound(.fan)])
        XCTAssertEqual(SoundMachineChoice(.white), .noise)
        XCTAssertEqual(SoundMachineChoice(.fan), .sound(.fan))
        XCTAssertEqual(SoundMachineChoice.noise.id, "noise")
    }

    /// The colour and the Tones are remembered, and settings saved before them still read.
    func testRemembersTheNoiseColourAndReadsOlderSettings() throws {
        let defaults = freshDefaults()
        let store = SoundMachineStore(defaults: defaults)
        XCTAssertEqual(store.noiseColor, .pink)
        store.remember(noiseColor: .fan)
        XCTAssertEqual(store.noiseColor, .pink, "only a noise colour")
        store.remember(noiseColor: .brown)
        store.remember(layers: [SoundMachineLayer(sound: .rain, tone: -0.5)])
        let again = SoundMachineStore(defaults: defaults)
        XCTAssertEqual(again.noiseColor, .brown)
        XCTAssertEqual(again.tone(for: .rain), -0.5, accuracy: 0.0001)
        XCTAssertEqual(again.tone(for: .wind), 0)

        let data = try XCTUnwrap(defaults.data(forKey: SoundMachineStore.storageKey))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "noiseColor")
        json.removeValue(forKey: "tones")
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: SoundMachineStore.storageKey)
        let older = SoundMachineStore(defaults: defaults)
        XCTAssertEqual(older.noiseColor, .pink)
        XCTAssertEqual(older.layers.map(\.sound), [.rain])
        XCTAssertNil(defaults.data(forKey: SoundMachineStore.storageKey + ".unreadable"))
    }

    // MARK: Recording-only sounds

    /// With no loops, a build plays the ten generated sounds and offers none of the
    /// nineteen recording-only ones anywhere: the grid's choices, Add to Mix, a tap.
    func testRecordingOnlySoundsAreAbsentWithoutTheirLoops() {
        XCTAssertEqual(SoundMachineEngine.availableSounds(in: nil), SoundMachineSound.generated)
        XCTAssertEqual(SoundMachineSound.generated.count, 10)
        XCTAssertEqual(SoundMachineSound.recordingOnly, [.dryer, .tent, .thunder, .lake, .cave, .underwater, .waterfall,
                                                         .shower, .forest, .frogs, .crickets, .summernight, .snowstorm,
                                                         .chimes, .clock, .purr, .train, .intercity, .airplane])
        XCTAssertTrue(SoundMachineSound.recordingOnly.isSubset(of: Set(SoundMachineSound.recordable)))
        XCTAssertEqual(SoundMachineChoice.all(available: SoundMachineSound.generated),
                       [.noise, .sound(.fan), .sound(.hairdryer), .sound(.rain), .sound(.ocean), .sound(.stream),
                        .sound(.fireplace), .sound(.wind)])
        let player = SoundMachinePlayer(store: SoundMachineStore(defaults: freshDefaults()))
        XCTAssertEqual(player.availableSounds, SoundMachineSound.generated, "the default before the apps say otherwise")
        XCTAssertFalse(player.choicesToAdd.contains(.sound(.thunder)))
        player.choose(.train)
        XCTAssertEqual(player.layers.map(\.sound), [.pink], "a tap on a sound this build lacks changes nothing")
        player.addLayer(.waterfall)
        XCTAssertEqual(player.layers.map(\.sound), [.pink])
    }

    /// Starting a sound this build lacks starts nothing, neither the sound nor Pink in its
    /// place, and says why; while Rain plays it leaves Rain playing.
    func testStartingASoundThisBuildLacksStartsNothingAndSaysWhy() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start, available: SoundMachineSound.generated)
        XCTAssertFalse(player.start(sound: .thunder, rule: .minutes(30)))
        XCTAssertEqual(player.problem, "Thunder isn't in this version of Baton.")
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.running)
        XCTAssertEqual(output.layers, [])

        XCTAssertTrue(player.start(sound: .rain, rule: .minutes(30)))
        XCTAssertNil(player.problem)
        XCTAssertFalse(player.start(choice: .sound(.crickets)))
        XCTAssertEqual(player.problem, "Crickets isn't in this version of Baton.")
        XCTAssertEqual(output.layers.map(\.sound), [.rain], "Rain plays on")
        XCTAssertEqual(player.endsAt, date("2026-11-04T22:30:00Z"))
        player.stopNow()
    }

    /// A saved mix of Train and Rain, in a build without Train, plays Rain at its own volume
    /// under the mix's name; a mix of Train alone starts nothing and says why.
    func testASavedMixWithTrainPlaysTheRestInABuildWithoutIt() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start, available: SoundMachineSound.generated)
        let rain = SoundMachineLayer(sound: .rain, volume: 0.7)
        XCTAssertTrue(player.start(mix: SoundMachineMix(name: "Night", layers: [SoundMachineLayer(sound: .train), rain])))
        XCTAssertEqual(output.layers, [rain])
        XCTAssertEqual(player.title, "Night")
        player.stopNow()

        XCTAssertFalse(player.start(mix: SoundMachineMix(name: "Commute", layers: [SoundMachineLayer(sound: .train)])))
        XCTAssertEqual(player.problem, "None of the sounds in Commute are in this version of Baton.")
        XCTAssertFalse(player.isPlaying)
        player.load(mix: SoundMachineMix(name: "Commute", layers: [SoundMachineLayer(sound: .train)]))
        XCTAssertEqual(player.layers, [rain], "loading it changes nothing either")
    }

    /// A remembered Thunder layer, from a build that had the loop, leaves the sheet of a build
    /// that does not; the store keeps it for one that does.
    func testARememberedLayerThisBuildLacksLeavesTheSheet() {
        let store = SoundMachineStore(defaults: freshDefaults())
        let rain = SoundMachineLayer(sound: .rain)
        store.remember(layers: [SoundMachineLayer(sound: .thunder), rain])
        let player = SoundMachinePlayer(store: store)
        player.bundledSounds = SoundMachineSound.generated
        XCTAssertEqual(player.layers, [rain])
        XCTAssertEqual(store.layers.map(\.sound), [.thunder, .rain])
        player.bundledSounds = SoundMachineSound.generated.union([.thunder])
        XCTAssertEqual(player.layers, [rain], "nothing comes back on its own")
    }

    /// Writes `seconds` of a sine at `frequency`, amplitude `amplitude`, both channels.
    private func writeSine(_ url: URL, frequency: Double, amplitude: Float, seconds: Int = 2) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let frames = 48_000 * seconds
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0 ..< frames {
            let x = amplitude * Float(sin(2 * Double.pi * frequency * Double(i) / 48_000))
            buffer.floatChannelData![0][i] = x
            buffer.floatChannelData![1][i] = x
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    private func steadyRMS(_ engine: SoundMachineEngine, blocks: Int = 15) throws -> Float {
        var sum: Float = 0, count = 0
        for block in 0 ..< blocks {
            let out = try engine.renderForTesting(frames: 4800)
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            guard block >= 3 else { continue } // past the player node's start
            let data = out.floatChannelData![0]
            for i in 0 ..< Int(out.frameLength) { sum += data[i] * data[i]; count += 1 }
        }
        return (sum / Float(count)).squareRoot()
    }

    /// With a bundled thunder loop, Thunder is available and plays from the file, and its
    /// volume and Tone apply. The loop is a 12 kHz sine at amplitude 0.1: RMS 0.0707, raised
    /// 6.5 dB (× 2.113) to 0.1494. Volume 0.5 halves it, 0.0747. Tone −1 puts the high shelf
    /// at −15 dB, well above its 3 kHz corner, so 0.0747 × 0.178 = 0.0133.
    func testABundledThunderLoopPlaysFromItsFileWithVolumeAndTone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sm-thunder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeSine(dir.appendingPathComponent("thunder.caf"), frequency: 12_000, amplitude: 0.1)
        XCTAssertEqual(SoundMachineEngine.availableSounds(in: dir), SoundMachineSound.generated.union([.thunder]))

        let engine = try SoundMachineEngine(assetsDirectory: dir, offlineMaxFrames: 4800)
        defer { engine.shutdown() }
        XCTAssertTrue(engine.availableSounds.contains(.thunder))
        XCTAssertFalse(engine.availableSounds.contains(.train))
        try engine.start()
        var layer = SoundMachineLayer(sound: .thunder, volume: 1)
        engine.apply(layers: [layer])
        XCTAssertTrue(engine.playsRecordingForTesting(.thunder))
        engine.finishRampsForTesting()
        engine.setMasterGain(1)
        XCTAssertEqual(try steadyRMS(engine), 0.1494, accuracy: 0.012, "0.0707 raised by 6.5 dB")

        layer.volume = 0.5
        engine.apply(layers: [layer])
        engine.finishRampsForTesting()
        XCTAssertEqual(try steadyRMS(engine), 0.0747, accuracy: 0.006, "half the volume, half the level")

        layer.tone = -1
        engine.apply(layers: [layer])
        XCTAssertEqual(try steadyRMS(engine), 0.0133, accuracy: 0.0035, "darker: the high shelf takes 15 dB off 12 kHz")
    }

    /// A recording-only sound whose loop is missing, or will not open, makes no voice and does
    /// not crash; the generated layer beside it plays.
    func testARecordingOnlySoundWithoutAWorkingLoopIsLeftOutQuietly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sm-broken-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("not audio".utf8).write(to: dir.appendingPathComponent("train.m4a"))
        let engine = try SoundMachineEngine(assetsDirectory: dir, offlineMaxFrames: 4800)
        defer { engine.shutdown() }
        try engine.start()
        engine.apply(layers: [SoundMachineLayer(sound: .train), SoundMachineLayer(sound: .crickets), SoundMachineLayer(sound: .pink)])
        XCTAssertEqual(engine.voiceCountForTesting, 1, "only Pink")
        XCTAssertFalse(engine.playsRecordingForTesting(.train))
        engine.finishRampsForTesting()
        engine.setMasterGain(1)
        XCTAssertGreaterThan(try steadyRMS(engine), 0.01, "Pink plays")
    }

    // MARK: Review fixes

    /// Rain at 15% under Brown at 80%; a tap on Ocean plays Ocean alone at full volume (1.0, as
    /// `start(sound:)` does), on Rain's layer so it crossfades, not at Rain's 0.15.
    func testATapOnAMixPlaysTheChosenSoundAtFullVolume() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start)
        let rain = SoundMachineLayer(sound: .rain, volume: 0.15)
        player.start(layers: [rain, SoundMachineLayer(sound: .brown, volume: 0.8)], rule: .minutes(60))
        player.choose(.ocean)
        XCTAssertEqual(output.layers.map(\.sound), [.ocean])
        XCTAssertEqual(output.layers[0].id, rain.id)
        XCTAssertEqual(output.layers[0].volume, 1, accuracy: 0.0001)
        player.stopNow()
    }

    /// The swap menu, like the colour control: Rain at Tone −0.4 becomes Wind with Wind's own
    /// Tone (0, never set), and back to Rain at −0.4.
    func testASwapTakesTheNewSoundsOwnTone() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, _) = makePlayer(start: start)
        let rain = SoundMachineLayer(sound: .rain, tone: -0.4)
        player.start(layers: [rain], rule: .minutes(60))
        player.swap(layer: rain.id, to: .wind)
        XCTAssertEqual(output.layers[0].tone, 0, accuracy: 0.0001)
        player.swap(layer: rain.id, to: .rain)
        XCTAssertEqual(output.layers[0].tone, -0.4, accuracy: 0.0001)
        player.stopNow()
    }

    /// A problem from a refused start goes once anything succeeds: a tap, an add, a swap, a
    /// start. The menus leave out a saved mix this build cannot play at all.
    func testAProblemClearsOnTheNextSuccessAndUnplayableMixesAreKnown() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, _, _) = makePlayer(start: start, available: SoundMachineSound.generated)
        let train = SoundMachineMix(name: "Commute", layers: [SoundMachineLayer(sound: .train)])
        let night = SoundMachineMix(name: "Night", layers: [SoundMachineLayer(sound: .train), SoundMachineLayer(sound: .rain)])
        XCTAssertFalse(player.canPlay(train))
        XCTAssertTrue(player.canPlay(night))
        for action: (SoundMachinePlayer) -> Void in [{ $0.choose(.wind) }, { $0.addLayer(.ocean) },
                                                    { $0.swap(layer: $0.layers[0].id, to: .stream) }] {
            player.start(sound: .thunder)
            XCTAssertNotNil(player.problem)
            action(player)
            XCTAssertNil(player.problem)
        }
    }

    /// Whatever cannot be read is left out, not the whole snapshot: a layer of a sound this
    /// build does not know (`harp`), that layer in a saved mix, a mix of nothing else, an
    /// unknown noise colour, an unknown sound's Tone. The rest stays, and the original is kept
    /// aside for a build that knows more.
    func testASnapshotWithAnUnknownSoundKeepsTheRest() throws {
        let defaults = freshDefaults()
        let key = SoundMachineStore.storageKey
        let store = SoundMachineStore(defaults: defaults)
        store.remember(layers: [SoundMachineLayer(sound: .wind), SoundMachineLayer(sound: .rain, tone: -0.2)])
        store.remember(masterVolume: 0.2)
        store.remember(rule: .minutes(30))
        _ = store.saveMix(name: "Storm", layers: [SoundMachineLayer(sound: .wind), SoundMachineLayer(sound: .rain)])
        _ = store.saveMix(name: "Woods", layers: [SoundMachineLayer(sound: .wind)])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(defaults.data(forKey: key))) as? [String: Any])
        var layers = try XCTUnwrap(json["layers"] as? [[String: Any]])
        layers[0]["sound"] = "harp"
        json["layers"] = layers
        var mixes = try XCTUnwrap(json["mixes"] as? [[String: Any]])
        for index in mixes.indices {
            var mixLayers = try XCTUnwrap(mixes[index]["layers"] as? [[String: Any]])
            mixLayers[0]["sound"] = "harp"
            mixes[index]["layers"] = mixLayers
        }
        json["mixes"] = mixes
        json["noiseColor"] = "violet"
        json["tones"] = ["harp": 0.3, "rain": -0.2]
        let written = try JSONSerialization.data(withJSONObject: json)
        defaults.set(written, forKey: key)

        let read = SoundMachineStore(defaults: defaults)
        XCTAssertEqual(read.layers.map(\.sound), [.rain])
        XCTAssertEqual(read.masterVolume, 0.2)
        XCTAssertEqual(read.rule, .minutes(30))
        XCTAssertEqual(read.mixes.map(\.name), ["Storm"], "Woods held only harp")
        XCTAssertEqual(read.mixes.first?.layers.map(\.sound), [.rain])
        XCTAssertEqual(read.noiseColor, .pink)
        XCTAssertEqual(read.tone(for: .rain), -0.2, accuracy: 0.0001)
        XCTAssertEqual(defaults.data(forKey: key + ".unreadable"), written, "the original, for a build that knows harp")
    }

    /// Baton 1.5.28 could not read a snapshot naming Thunder, kept it under `.unreadable`,
    /// started over and saved, so the main key lost the mixes. This build reads the copy and
    /// brings its mixes back, then removes the copy. A set-aside "night" (Crickets) whose name
    /// a different "Night" (Brown) saved since has taken comes back as "night (2)", not lost.
    func testAnUnreadableCopyIsRecovered() throws {
        let defaults = freshDefaults()
        let key = SoundMachineStore.storageKey
        let older = SoundMachineStore(defaults: defaults)
        _ = older.saveMix(name: "Thunderstorm", layers: [SoundMachineLayer(sound: .thunder), SoundMachineLayer(sound: .rain)])
        _ = older.saveMix(name: "night", layers: [SoundMachineLayer(sound: .crickets)])
        let copy = try XCTUnwrap(defaults.data(forKey: key))
        defaults.removeObject(forKey: key)
        let fresh = SoundMachineStore(defaults: defaults)
        _ = fresh.saveMix(name: "Night", layers: [SoundMachineLayer(sound: .brown)])
        defaults.set(copy, forKey: key + ".unreadable")

        let store = SoundMachineStore(defaults: defaults)
        XCTAssertEqual(store.mixes.map(\.name), ["Night", "Thunderstorm", "night (2)"])
        XCTAssertEqual(store.mixes.map { $0.layers.map(\.sound) }, [[.brown], [.thunder, .rain], [.crickets]])
        XCTAssertNil(defaults.data(forKey: key + ".unreadable"), "recovered, so the copy goes")
        XCTAssertEqual(SoundMachineStore(defaults: defaults).mixes.map(\.name), ["Night", "Thunderstorm", "night (2)"],
                       "and it is saved")
    }

    /// Saves `mixes` as the main settings and `aside` as the set-aside copy, then reads them.
    private func recover(main mixes: [SoundMachineMix], aside: [SoundMachineMix]) throws -> (SoundMachineStore, UserDefaults) {
        let defaults = freshDefaults()
        let key = SoundMachineStore.storageKey
        func snapshot(_ mixes: [SoundMachineMix]) throws -> Data {
            let scratch = freshDefaults()
            let store = SoundMachineStore(defaults: scratch)
            for mix in mixes { _ = store.saveMix(name: mix.name, layers: mix.layers) }
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(scratch.data(forKey: key))) as? [String: Any])
            // saveMix gives each mix a new id; put back the ones these tests choose.
            json["mixes"] = try mixes.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
            return try JSONSerialization.data(withJSONObject: json)
        }
        defaults.set(try snapshot(mixes), forKey: key)
        defaults.set(try snapshot(aside), forKey: key + ".unreadable")
        return (SoundMachineStore(defaults: defaults), defaults)
    }

    /// The same mix, read here without its Thunder layer and saved: the copy's fuller version
    /// comes back in its place, under the name it has now.
    func testTheSameMixComesBackFullerInPlace() throws {
        let id = UUID()
        let rain = SoundMachineLayer(sound: .rain)
        let (store, defaults) = try recover(
            main: [SoundMachineMix(id: id, name: "Storm here", layers: [rain])],
            aside: [SoundMachineMix(id: id, name: "Storm", layers: [SoundMachineLayer(sound: .thunder), rain])])
        XCTAssertEqual(store.mixes.map(\.id), [id])
        XCTAssertEqual(store.mixes.first?.name, "Storm here")
        XCTAssertEqual(store.mixes.first?.layers.map(\.sound), [.thunder, .rain])
        XCTAssertNil(defaults.data(forKey: SoundMachineStore.storageKey + ".unreadable"))
    }

    /// A set-aside mix with the same sounds, volumes and Tones as one here, under any name and
    /// id, is already back and is not added twice.
    func testAnIdenticalMixIsNotAddedTwice() throws {
        let (store, _) = try recover(
            main: [SoundMachineMix(name: "Rainy", layers: [SoundMachineLayer(sound: .rain, volume: 0.7, tone: -0.3)])],
            aside: [SoundMachineMix(name: "Wet", layers: [SoundMachineLayer(sound: .rain, volume: 0.7, tone: -0.3)])])
        XCTAssertEqual(store.mixes.map(\.name), ["Rainy"])
    }

    /// A mix renamed and changed here keeps its id; the set-aside version of it, now different,
    /// comes back as a mix of its own with a new id, so no two mixes ever share one.
    func testARecoveredMixNeverSharesAnId() throws {
        let id = UUID()
        let (store, _) = try recover(
            main: [SoundMachineMix(id: id, name: "Evening", layers: [SoundMachineLayer(sound: .wind)])],
            aside: [SoundMachineMix(id: id, name: "Dusk", layers: [SoundMachineLayer(sound: .stream)])])
        XCTAssertEqual(store.mixes.map(\.name), ["Evening", "Dusk"])
        XCTAssertEqual(store.mixes.first?.id, id)
        XCTAssertEqual(Set(store.mixes.map(\.id)).count, 2)
        XCTAssertEqual(store.mixes.last?.layers.map(\.sound), [.stream])
    }

    /// Settings saved before the Noise tile name no colour; a remembered Brown layer makes the
    /// tile Brown, not Pink.
    func testOlderSettingsTakeTheNoiseColourFromTheRememberedLayer() throws {
        let defaults = freshDefaults()
        let key = SoundMachineStore.storageKey
        let store = SoundMachineStore(defaults: defaults)
        store.remember(layers: [SoundMachineLayer(sound: .rain), SoundMachineLayer(sound: .brown)])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(defaults.data(forKey: key))) as? [String: Any])
        json.removeValue(forKey: "noiseColor")
        json.removeValue(forKey: "tones")
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: key)
        XCTAssertEqual(SoundMachineStore(defaults: defaults).noiseColor, .brown)
    }

    /// A thunder loop that exists but will not open is tried once: after that Thunder is no
    /// longer offered and a later apply (a slider moving) does not open the file again.
    func testALoopThatWillNotOpenIsTriedOnceAndThenNotOffered() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sm-once-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("not audio".utf8).write(to: dir.appendingPathComponent("thunder.m4a"))
        let engine = try SoundMachineEngine(assetsDirectory: dir, offlineMaxFrames: 4800)
        defer { engine.shutdown() }
        XCTAssertTrue(engine.availableSounds.contains(.thunder), "offered until it is tried")
        try engine.start()
        var layer = SoundMachineLayer(sound: .thunder)
        engine.apply(layers: [layer])
        XCTAssertEqual(engine.loopOpenAttemptsForTesting, 1)
        XCTAssertFalse(engine.availableSounds.contains(.thunder))
        layer.volume = 0.8
        engine.apply(layers: [layer])
        engine.apply(layers: [layer])
        XCTAssertEqual(engine.loopOpenAttemptsForTesting, 1, "not tried again")
        XCTAssertEqual(engine.voiceCountForTesting, 0)
    }

    func testANewStartWhilePlayingReplacesWithoutRestartingTheOutput() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .pink, rule: .minutes(30))
        clock.now = start.addingTimeInterval(600)
        player.start(sound: .rain, rule: .minutes(30))
        XCTAssertEqual(output.starts, 1)
        XCTAssertEqual(output.layers.map(\.sound), [.rain])
        XCTAssertEqual(player.endsAt, clock.now.addingTimeInterval(30 * 60))
        player.stopNow()
    }

    func testSuspensionHoldsAndResumes() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        player.start(sound: .brown, rule: .minutes(30))
        player.suspend()
        XCTAssertFalse(output.running)
        clock.now = start.addingTimeInterval(60)
        player.resumeAfterSuspension()
        XCTAssertTrue(output.running)
        XCTAssertTrue(player.isPlaying)
        player.suspend()
        clock.now = start.addingTimeInterval(31 * 60)
        player.resumeAfterSuspension()
        XCTAssertFalse(player.isPlaying, "the run ended during the call")
    }

    /// An internal task review: a call that outlasts the alarm the machine was fading out for
    /// ends the run. "The next alarm" is tomorrow's by then, so only the end already found
    /// says so; and nothing reactivates the audio session for a run that is over.
    func testACallThatOutlastsTheEndFinishesWithoutStartingAgain() {
        let start = date("2026-11-04T22:00:00Z")
        let alarm = date("2026-11-05T07:00:00Z")
        let (player, output, clock) = makePlayer(start: start, alarm: alarm)
        clock.alarmRepeatsDaily = true
        var willStarts = 0
        player.willStart = { willStarts += 1 }
        player.start(sound: .brown, rule: .minutes(12 * 60))
        XCTAssertEqual(willStarts, 1)
        clock.now = alarm.addingTimeInterval(-600)
        player.tick()
        XCTAssertEqual(player.endsAt, alarm)
        player.suspend()
        clock.now = alarm.addingTimeInterval(300)
        player.resumeAfterSuspension()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.running)
        XCTAssertEqual(output.starts, 1, "the output is not started again")
        XCTAssertEqual(willStarts, 1, "the audio session is not reactivated")
    }

    /// A call that ends before the end: it carries on as before, the end unchanged.
    func testACallThatEndsBeforeTheEndResumes() {
        let start = date("2026-11-04T22:00:00Z")
        let (player, output, clock) = makePlayer(start: start)
        var willStarts = 0
        player.willStart = { willStarts += 1 }
        player.start(sound: .brown, rule: .minutes(30))
        clock.now = start.addingTimeInterval(120)
        player.tick()
        player.suspend()
        clock.now = start.addingTimeInterval(300)
        player.resumeAfterSuspension()
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(output.running)
        XCTAssertEqual(output.starts, 2)
        XCTAssertEqual(willStarts, 2, "the audio session is activated again")
        XCTAssertEqual(output.gain, 0.3, accuracy: 0.0001)
        XCTAssertEqual(player.endsAt, start.addingTimeInterval(30 * 60))
        player.stopNow()
    }

    // MARK: Sound

    /// Average power at `frequency` over many Hann-windowed blocks (Goertzel).
    private func power(_ samples: [Float], at frequency: Double, sampleRate: Double = 48_000, block: Int = 4096) -> Double {
        var total = 0.0
        var blocks = 0
        var offset = 0
        let coefficient = 2 * cos(2 * Double.pi * frequency / sampleRate)
        while offset + block <= samples.count {
            var s1 = 0.0, s2 = 0.0
            for i in 0 ..< block {
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(block - 1))
                let s = Double(samples[offset + i]) * window + coefficient * s1 - s2
                s2 = s1
                s1 = s
            }
            total += s1 * s1 + s2 * s2 - coefficient * s1 * s2
            blocks += 1
            offset += block
        }
        return total / Double(blocks)
    }

    private func slopePerOctave(_ color: NoiseSource.Color) -> Double {
        let samples = NoiseSource(color: color, seed: 12345).samplesForTesting(48_000 * 8)
        // Several neighbouring bins per octave point, averaged, steady the estimate.
        func band(_ f: Double) -> Double { (0 ..< 5).map { power(samples, at: f * (1 + 0.02 * Double($0))) }.reduce(0, +) }
        let points = [200.0, 400, 800, 1600, 3200]
        let slopes = zip(points, points.dropFirst()).map { 10 * log10(band($1) / band($0)) }
        return slopes.reduce(0, +) / Double(slopes.count)
    }

    func testNoiseSlopes() {
        XCTAssertEqual(slopePerOctave(.white), 0, accuracy: 1.0)
        XCTAssertEqual(slopePerOctave(.pink), -3, accuracy: 1.0)
        XCTAssertEqual(slopePerOctave(.brown), -6, accuracy: 1.0)
    }

    /// Brown is brown from the deep bass up: −6 dB per octave from 40 to 80 Hz,
    /// not only above 100 Hz, which the old 151 Hz corner was not (it measured about −0.4 there).
    /// Its 10 Hz corner and 20 Hz high-pass take 0.2 dB from the 40 to 80 Hz octave in theory
    /// (−5.8), inside the tolerance. Below 20 Hz there is little left, and it never drifts.
    func testBrownFallsSixDecibelsAnOctaveFromTheDeepBass() {
        let samples = NoiseSource(color: .brown, seed: 2024).samplesForTesting(48_000 * 90)
        for (octave, slope) in zip(Self.brownOctaves, brownSlopes(samples)) {
            print("brown \(Int(octave)) to \(Int(2 * octave)) Hz: \(slope) dB per octave")
            XCTAssertEqual(slope, -6, accuracy: 1.0, "brown from \(Int(octave)) to \(Int(2 * octave)) Hz")
        }
        let spectrum = welch(samples, length: 65_536)
        let below20 = spectrum.share(below: 20), below10 = spectrum.share(below: 10)
        print("brown: \(below20 * 100)% of its power below 20 Hz, \(below10 * 100)% below 10 Hz")
        XCTAssertLessThan(below20, 0.12, "little infrasound")
        XCTAssertLessThan(below10, 0.01, "next to nothing below 10 Hz")
        // No drift: one-second means stay a small fraction of the level.
        let rms = Self.rms(samples)
        let means = stride(from: 0, to: samples.count, by: 48_000).map { start in
            Double(samples[start ..< start + 48_000].reduce(0, +)) / 48_000
        }
        XCTAssertLessThan(means.map(abs).max() ?? 1, 0.05 * Double(rms), "no drift")
    }

    /// The octaves the brown's slope is read over, by their lower edge.
    private static let brownOctaves: [Double] = [40, 100, 200]

    /// Brown's slope over each of `brownOctaves`, in dB per octave: the mean power density of a
    /// ±20% band around each end, from a Welch spectrum of 1.5 Hz bins. A band of bins, not a
    /// few single ones, keeps a minute and a half's estimate within a few tenths of a decibel
    /// whatever the seed. The design's filters make it −5.8, −6.0 and −6.0 in theory.
    private func brownSlopes(_ samples: [Float]) -> [Double] {
        let spectrum = welch(samples, length: 32_768)
        func density(_ f: Double) -> Double {
            let bins = spectrum.bins.indices.filter { Double($0) * spectrum.bin >= 0.8 * f && Double($0) * spectrum.bin < 1.2 * f }
            return bins.map { spectrum.bins[$0] }.reduce(0, +) / Double(bins.count)
        }
        return Self.brownOctaves.map { 10 * log10(density(2 * $0) / density($0)) }
    }

    func testTheFanIsAirAroundItsBandOverARumble() {
        let samples = NoiseSource(color: .fan, seed: 4242).samplesForTesting(48_000 * 8)
        let air = power(samples, at: 450)
        XCTAssertGreaterThan(air, power(samples, at: 3_200) * 4, "the airflow band stands above the hiss")
        XCTAssertGreaterThan(power(samples, at: 80), power(samples, at: 3_200), "a low rumble under it")
    }

    /// The fan's blades: its air pulses at the blade-pass rate, which this design puts at a box
    /// fan's 30 to 42 Hz. The envelope of its 300 Hz to 4 kHz band (where the pulsing is heard)
    /// has a peak there well above the envelope's floor; a noise with no blades has none. The
    /// old fan, brown under a band of air, had none.
    func testTheFanHasTheWhirrOfItsBlades() {
        func whirr(_ color: NoiseSource.Color) -> (excess: Double, at: Double) {
            let envelope = bandEnvelope(NoiseSource(color: color, seed: 99).samplesForTesting(48_000 * 32))
            func line(_ f: Double) -> Double { power(envelope, at: f, sampleRate: 1_000, block: 2_048) }
            let peak = stride(from: 30.0, through: 42, by: 0.25).map { ($0, line($0)) }.max { $0.1 < $1.1 }!
            // The floor: the median from 10 to 200 Hz, away from the line and its harmonic.
            let floor = stride(from: 10.0, through: 200, by: 1)
                .filter { !(26 ... 46).contains($0) && !(56 ... 88).contains($0) }
                .map(line).sorted()
            let median = floor[floor.count / 2]
            return (10 * log10(peak.1 / median), peak.0)
        }
        let fan = whirr(.fan), brown = whirr(.brown)
        print("fan whirr: \(fan.excess) dB above the envelope's floor at \(fan.at) Hz; brown: \(brown.excess) dB")
        XCTAssertGreaterThan(fan.excess, 10, "the fan's air pulses with its blades")
        XCTAssertLessThan(brown.excess, 6, "a plain noise does not")
    }

    /// The hair dryer: a jet of air brighter than the fan's, its hiss highest around 2 kHz
    /// rather than the fan's 450 Hz, with the motor's whine a line at 900 Hz that stands over
    /// the hiss beside it but stays faint.
    func testTheHairDryerIsABrightJetWithAFaintWhine() {
        let samples = NoiseSource(color: .hairDryer, seed: 4242).samplesForTesting(48_000 * 8)
        XCTAssertGreaterThan(power(samples, at: 2_200), power(samples, at: 450) * 2, "the jet is bright")
        XCTAssertGreaterThan(power(samples, at: 2_200), power(samples, at: 12_000) * 10, "its top is rolled off")
        let line = power(samples, at: 900, block: 16_384)
        let beside = (power(samples, at: 760, block: 16_384) + power(samples, at: 1_060, block: 16_384)) / 2
        let whine = 10 * log10(line / beside)
        print("hair dryer whine: \(whine) dB over the hiss beside it")
        XCTAssertGreaterThan(whine, 6, "the motor's whine is there")
        XCTAssertLessThan(whine, 20, "and faint")
    }

    /// The five (the four noises and Hair Dryer) are told apart on a phone speaker, which
    /// plays little below 400 Hz. In the bands it does play, 500 Hz to 2 kHz, 2 to 8 kHz and 8 to 16 kHz,
    /// every pair at its playing level differs by at least 6 dB in at least one band. The old
    /// fan was mostly the brown, under 3 dB from it in every band.
    func testTheGeneratedNoisesDifferOnAPhoneSpeaker() {
        let bands = [(500.0, 2_000.0), (2_000, 8_000), (8_000, 16_000)]
        let colors: [NoiseSource.Color] = [.white, .pink, .brown, .fan, .hairDryer]
        let levels = colors.map { color in
            welch(NoiseSource(color: color, seed: 555).samplesForTesting(48_000 * 20), length: 8_192)
        }.map { spectrum in bands.map { 10 * log10(spectrum.power(from: $0.0, to: $0.1)) } }
        for i in colors.indices {
            print("\(colors[i]): " + levels[i].map { String(format: "%.1f", $0) }.joined(separator: ", ") + " dB")
            for j in colors.indices where j > i {
                let distance = zip(levels[i], levels[j]).map { abs($0 - $1) }.max()!
                print("  \(colors[i]) vs \(colors[j]): \(distance) dB")
                XCTAssertGreaterThanOrEqual(distance, 6, "\(colors[i]) and \(colors[j]) on a phone speaker")
            }
        }
    }

    /// The four play equally loud by BS.1770 (K-weighted) loudness, within 1 LU, and Pink is
    /// where it was, −20 dBFS RMS. The old RMS match left white 3.3 LU louder
    /// than pink and brown 1.5 LU quieter. Measured with the standard's own 48 kHz
    /// coefficients, not the generator's filters.
    func testTheNoisesAreLoudnessMatched() {
        let colors: [NoiseSource.Color] = [.white, .pink, .brown, .fan, .hairDryer]
        let samples = colors.map { NoiseSource(color: $0, seed: 31).samplesForTesting(48_000 * 20) }
        let loudness = samples.map(Self.loudness)
        let pink = loudness[1]
        for (color, value) in zip(colors, loudness) {
            print("\(color): \(value) LUFS (one channel), \(value - pink) LU from pink")
            XCTAssertEqual(value, pink, accuracy: 1, "\(color) is as loud as pink")
        }
        XCTAssertEqual(20 * log10(Double(Self.rms(samples[1])) / Double(NoiseSource.targetRMS)), 0, accuracy: 0.5,
                       "pink still plays at −20 dBFS RMS")
    }

    /// Every noise is finite and well under full scale before the last guard: read without it,
    /// the raw peak stays under 0.9, and the guard's knee at 0.75 is almost never reached
    /// (fewer than one sample in 20,000; over twenty minutes the deep Brown passed it in about
    /// one sample in 290,000, and the others never).
    func testNoisesAreFiniteAndWellUnderFullScale() {
        for color in [NoiseSource.Color.white, .pink, .brown, .fan, .hairDryer] {
            let (left, right) = NoiseSource(color: color, seed: 777, guarded: false).stereoForTesting(48_000 * 30)
            for x in [left, right] {
                XCTAssertFalse(x.contains { !$0.isFinite }, "\(color)")
                XCTAssertLessThan(x.map(abs).max() ?? 0, 0.9, "\(color) raw peak")
                XCTAssertLessThan(x.filter { abs($0) > 0.75 }.count, x.count / 20_000, "\(color) reaches the guard")
            }
            // Each side its own noise: wide, so nearly uncorrelated.
            var lr = 0.0, ll = 0.0, rr = 0.0
            for i in left.indices { lr += Double(left[i] * right[i]); ll += Double(left[i] * left[i]); rr += Double(right[i] * right[i]) }
            XCTAssertLessThan(abs(lr / (ll * rr).squareRoot()), 0.1, "\(color) is wide")
        }
    }

    /// The render thread may not allocate: forty seconds of each noise, in debug.
    func testNoiseRenderAllocatesNothing() throws {
        try XCTSkipUnless(AllocationCounter.isAvailable, "malloc_logger is not available here")
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { left.deallocate(); right.deallocate() }
        for color in [NoiseSource.Color.white, .pink, .brown, .fan, .hairDryer] {
            let source = NoiseSource(color: color, seed: 5)
            source.render(left: left, right: right, frames: 512)
            let count = AllocationCounter.measure {
                var n = 0 // `while`: a debug build's range loop allocates on every pass
                while n < 3_750 { source.render(left: left, right: right, frames: 512); n += 1 }
            }
            XCTAssertEqual(count, 0, "\(color)")
        }
    }

    /// Four layers all night on a phone: each noise costs under 1.5% of real time in a release
    /// build (`swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG`). A debug build
    /// is only reported.
    func testNoiseRenderCost() {
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { left.deallocate(); right.deallocate() }
        for color in [NoiseSource.Color.white, .pink, .brown, .fan, .hairDryer] {
            let source = NoiseSource(color: color, seed: 6)
            let start = DispatchTime.now().uptimeNanoseconds
            var n = 0
            while n < 60 * 48_000 / 512 { source.render(left: left, right: right, frames: 512); n += 1 }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let optimised = !_isDebugAssertConfiguration()
            print("\(color): 60 s in \(seconds) s, \(seconds / 60 * 100)% of real time (\(optimised ? "release" : "debug"))")
            if optimised { XCTAssertLessThan(seconds / 60, 0.015, "\(color)") }
        }
    }

    // MARK: Measures for the noises, independent of the generators' own filters

    private static func rms(_ x: [Float]) -> Float {
        var sum = 0.0
        for v in x { sum += Double(v * v) }
        return Float((sum / Double(max(x.count, 1))).squareRoot())
    }

    /// A direct form I biquad from given coefficients, in double precision.
    private struct TestBiquad {
        let b: (Double, Double, Double), a: (Double, Double)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        init(b: (Double, Double, Double), a: (Double, Double)) { self.b = b; self.a = a }
        mutating func process(_ x: Double) -> Double {
            let y = b.0 * x + b.1 * x1 + b.2 * x2 - a.0 * y1 - a.1 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return y
        }
        /// Butterworth sections by the bilinear transform: a second order low- or high-pass.
        static func butterworth(highPass: Bool, frequency: Double, sampleRate: Double = 48_000) -> TestBiquad {
            let k = tan(Double.pi * frequency / sampleRate), q = 1 / 2.0.squareRoot()
            let norm = 1 / (1 + k / q + k * k)
            let a = (2 * (k * k - 1) * norm, (1 - k / q + k * k) * norm)
            if highPass { return TestBiquad(b: (norm, -2 * norm, norm), a: a) }
            return TestBiquad(b: (k * k * norm, 2 * k * k * norm, k * k * norm), a: a)
        }
    }

    /// Ungated loudness of one channel by ITU-R BS.1770-4, with the standard's published
    /// 48 kHz K-weighting coefficients, skipping the first second.
    private static func loudness(_ x: [Float]) -> Double {
        var shelf = TestBiquad(b: (1.53512485958697, -2.69169618940638, 1.19839281085285),
                               a: (-1.69065929318241, 0.73248077421585))
        var highPass = TestBiquad(b: (1, -2, 1), a: (-1.99004745483398, 0.99007225036621))
        var sum = 0.0
        for (i, v) in x.enumerated() {
            let y = highPass.process(shelf.process(Double(v)))
            if i >= 48_000 { sum += y * y }
        }
        return -0.691 + 10 * log10(sum / Double(x.count - 48_000))
    }

    /// The power envelope of `x` between 300 Hz and 4 kHz, at 1 kHz, its mean removed.
    private func bandEnvelope(_ x: [Float]) -> [Float] {
        var high = TestBiquad.butterworth(highPass: true, frequency: 300)
        var low = TestBiquad.butterworth(highPass: false, frequency: 4_000)
        var envelope: [Float] = []
        var sum = 0.0, n = 0
        for v in x {
            let y = low.process(high.process(Double(v)))
            sum += y * y; n += 1
            if n == 48 { envelope.append(Float(sum / 48)); sum = 0; n = 0 }
        }
        let mean = envelope.reduce(0, +) / Float(envelope.count)
        return envelope.map { $0 - mean }
    }

    /// A one-sided Welch power spectrum: Hann windows of `length`, half overlapped, scaled so
    /// the bins sum to the signal's mean power.
    private struct Spectrum {
        let bins: [Double]
        let bin: Double
        func power(from low: Double, to high: Double) -> Double {
            var sum = 0.0
            for k in bins.indices where Double(k) * bin >= low && Double(k) * bin < high { sum += bins[k] }
            return sum
        }
        func share(below f: Double) -> Double { power(from: 0, to: f) / bins.reduce(0, +) }
    }

    private func welch(_ x: [Float], length n: Int) -> Spectrum {
        let log2n = vDSP_Length(log2(Double(n)))
        let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        let windowPower = window.reduce(0.0) { $0 + Double($1 * $1) }
        var power = [Double](repeating: 0, count: n / 2)
        var real = [Float](repeating: 0, count: n / 2), imag = real, segment = window
        var count = 0
        for start in stride(from: 0, through: x.count - n, by: n / 2) {
            for i in 0 ..< n { segment[i] = x[start + i] * window[i] }
            real.withUnsafeMutableBufferPointer { re in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    segment.withUnsafeBytes { raw in
                        vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(n / 2))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            // vDSP's forward transform is twice the DFT; a one-sided bin counts twice. DC and
            // Nyquist share slot 0 and are left out: there is nothing there to measure.
            for k in 1 ..< n / 2 { power[k] += Double(real[k] * real[k] + imag[k] * imag[k]) / (2 * Double(n) * windowPower) }
            count += 1
        }
        return Spectrum(bins: power.map { $0 / Double(max(count, 1)) }, bin: 48_000 / Double(n))
    }

    /// Writes 20 seconds of each noise for a person to listen to, 48 kHz stereo 24-bit WAV at
    /// the level it plays, when `SOUND_MACHINE_SAMPLE_DIR` names a folder. Skipped otherwise.
    func testWriteListeningSamples() throws {
        guard let dir = ProcessInfo.processInfo.environment["SOUND_MACHINE_SAMPLE_DIR"] else {
            throw XCTSkip("set SOUND_MACHINE_SAMPLE_DIR to write listening samples")
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        for (name, color) in [("white", NoiseSource.Color.white), ("pink", .pink), ("brown", .brown), ("fan", .fan),
                              ("hairdryer", .hairDryer)] {
            let (left, right) = NoiseSource(color: color, seed: 2026).stereoForTesting(48_000 * 20)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count))!
            buffer.frameLength = buffer.frameCapacity
            for i in left.indices {
                buffer.floatChannelData![0][i] = left[i]
                buffer.floatChannelData![1][i] = right[i]
            }
            let url = URL(fileURLWithPath: dir).appendingPathComponent("sound-machine-\(name).wav")
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
    }

    /// The modelled sounds play through the engine, four at full volume and then the fifth with
    /// the noises, without clipping and with no recording bundled.
    func testEveryModelledSoundPlaysThroughTheEngineWithoutClipping() throws {
        for group in [[SoundMachineSound.rain, .ocean, .stream, .fireplace], [.wind, .white, .pink, .brown]] {
            let engine = try SoundMachineEngine(assetsDirectory: nil, offlineMaxFrames: 4800)
            defer { engine.shutdown() }
            try engine.start()
            engine.apply(layers: group.map { SoundMachineLayer(sound: $0, volume: 1) })
            XCTAssertFalse(group.contains { engine.playsRecordingForTesting($0) })
            engine.finishRampsForTesting()
            engine.setMasterGain(1)
            var peak: Float = 0, sum: Float = 0, count = 0
            for _ in 0 ..< 50 { // five seconds
                let buffer = try engine.renderForTesting(frames: 4800)
                for channel in 0 ..< Int(buffer.format.channelCount) {
                    let data = buffer.floatChannelData![channel]
                    for i in 0 ..< Int(buffer.frameLength) {
                        XCTAssertTrue(data[i].isFinite)
                        peak = max(peak, abs(data[i]))
                        sum += data[i] * data[i]
                        count += 1
                    }
                }
            }
            XCTAssertLessThanOrEqual(peak, 1, "\(group)")
            XCTAssertGreaterThan((sum / Float(count)).squareRoot(), 0.05, "\(group) makes sound")
        }
    }

    func testFourLoudLayersThroughTheEngineDoNotClip() throws {
        let engine = try SoundMachineEngine(assetsDirectory: nil, offlineMaxFrames: 4096)
        defer { engine.shutdown() }
        XCTAssertEqual(engine.availableSounds, SoundMachineSound.generated, "every generated sound, none recording-only")
        try engine.start()
        let layers = [SoundMachineSound.white, .pink, .brown, .fan].map { SoundMachineLayer(sound: $0, volume: 1) }
        engine.apply(layers: layers)
        engine.finishRampsForTesting()
        engine.setMasterGain(1)
        var peak: Float = 0
        var sum: Float = 0
        var count = 0
        for _ in 0 ..< 120 {
            let buffer = try engine.renderForTesting(frames: 4096)
            guard let data = buffer.floatChannelData else { return XCTFail("no data") }
            for channel in 0 ..< Int(buffer.format.channelCount) {
                for i in 0 ..< Int(buffer.frameLength) {
                    let x = data[channel][i]
                    XCTAssertTrue(x.isFinite)
                    peak = max(peak, abs(x))
                    sum += x * x
                    count += 1
                }
            }
        }
        XCTAssertLessThanOrEqual(peak, 1)
        XCTAssertGreaterThan((sum / Float(count)).squareRoot(), 0.05, "it is actually making sound")
    }

    /// A bundled recording is raised by `recordingGainDB` so it plays level with the generated
    /// sounds: a quiet loop of RMS 0.01, kept well under the limiter, comes out about 6.5 dB
    /// up (×2.11), not as quiet as it was made (review finding).
    func testARecordingIsRaisedToTheGeneratedSoundsLevel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sm-level-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        // Pink noise, which plays at RMS 0.1, scaled to 0.01, two seconds, both channels.
        let samples = NoiseSource(color: .pink, seed: 3).samplesForTesting(48_000 * 2).map { $0 * 0.1 }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0 ..< 2 { for (i, x) in samples.enumerated() { buffer.floatChannelData![channel][i] = x } }
        do {
            let file = try AVAudioFile(forWriting: dir.appendingPathComponent("ocean.caf"), settings: format.settings)
            try file.write(from: buffer)
        }
        let engine = try SoundMachineEngine(assetsDirectory: dir, offlineMaxFrames: 4800)
        defer { engine.shutdown() }
        try engine.start()
        engine.apply(layers: [SoundMachineLayer(sound: .ocean, volume: 1)])
        XCTAssertTrue(engine.playsRecordingForTesting(.ocean))
        engine.finishRampsForTesting()
        engine.setMasterGain(1)
        var sum: Float = 0, count = 0
        for block in 0 ..< 15 {
            let out = try engine.renderForTesting(frames: 4800)
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            guard block >= 3 else { continue } // past the player node's start
            let data = out.floatChannelData![0]
            for i in 0 ..< Int(out.frameLength) { sum += data[i] * data[i]; count += 1 }
        }
        let rms = (sum / Float(count)).squareRoot()
        XCTAssertEqual(rms, 0.0211, accuracy: 0.0025, "0.01 raised by 6.5 dB")
    }

    /// A recorded loop plays from its file and keeps looping past its own length: two seconds
    /// of loop, eight seconds rendered, sound all the way.
    func testARecordedLoopPlaysFromItsFileAndLoops() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sm-loops-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let samples = NoiseSource(color: .brown, seed: 9).samplesForTesting(48_000 * 2)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0 ..< 2 { for (i, x) in samples.enumerated() { buffer.floatChannelData![channel][i] = x } }
        do {
            let file = try AVAudioFile(forWriting: dir.appendingPathComponent("rain.caf"), settings: format.settings)
            try file.write(from: buffer)
        }
        XCTAssertEqual(SoundMachineEngine.availableSounds(in: dir), SoundMachineSound.generated, "rain is generated anyway")

        let engine = try SoundMachineEngine(assetsDirectory: dir, offlineMaxFrames: 4800)
        defer { engine.shutdown() }
        try engine.start()
        engine.apply(layers: [SoundMachineLayer(sound: .rain, volume: 1)])
        XCTAssertTrue(engine.playsRecordingForTesting(.rain), "the bundled loop stands in for the generated rain")
        engine.finishRampsForTesting()
        engine.setMasterGain(1)
        var quietBlocks = 0
        var quietAt: [String] = []
        for block in 0 ..< 80 { // 80 × 0.1 s = 8 s, four times the loop
            let out = try engine.renderForTesting(frames: 4800)
            let data = out.floatChannelData![0]
            var sum: Float = 0
            for i in 0 ..< Int(out.frameLength) { sum += data[i] * data[i] }
            let rms = (sum / Float(out.frameLength)).squareRoot()
            // The very first render after `play()` is the player node starting, which the
            // master's ten-second fade in covers in use. The seams are what this is about.
            if block > 0, rms < 0.01 { quietBlocks += 1; quietAt.append("\(block): \(rms)") }
            // The loop's next pass is queued from the main actor; give it its turn.
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertEqual(quietBlocks, 0, "no silent tenth of a second, the seams included: \(quietAt)")
    }

    func testRemovedLayersFadeAndDetach() throws {
        let engine = try SoundMachineEngine(assetsDirectory: nil, offlineMaxFrames: 4096)
        defer { engine.shutdown() }
        try engine.start()
        let pink = SoundMachineLayer(sound: .pink)
        let brown = SoundMachineLayer(sound: .brown)
        engine.apply(layers: [pink, brown])
        XCTAssertEqual(engine.voiceCountForTesting, 2)
        engine.apply(layers: [pink])
        engine.finishRampsForTesting()
        XCTAssertEqual(engine.voiceCountForTesting, 1)
        var swapped = pink
        swapped.source = .builtIn(.white)
        engine.apply(layers: [swapped])
        XCTAssertEqual(engine.voiceCountForTesting, 2, "the old sound fades while the new one comes in")
        engine.finishRampsForTesting()
        XCTAssertEqual(engine.voiceCountForTesting, 1)
        _ = try engine.renderForTesting(frames: 4096)
    }
}

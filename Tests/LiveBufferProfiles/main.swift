import Foundation
import Synchronization

let suite = "Prism.LiveBufferTests." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let clock = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
func advance(_ seconds: Double) { clock.withLock { $0.addTimeInterval(seconds) } }
func openProfiles() -> LiveBufferProfiles {
    LiveBufferProfiles(defaults: UserDefaults(suiteName: suite)!, now: { clock.withLock { $0 } })
}

var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
    checks += 1
}

let key = "roformer/responsive"
let profiles = openProfiles()
func estimate(_ store: LiveBufferProfiles, _ plan: String = "roformer/responsive",
              _ condition: LiveBufferCondition = .normal) -> Double? {
    store.estimate(key: plan, condition: condition)
}

expect(estimate(profiles) == nil, "empty")
for invalid: Double in [0, -1, .infinity, .nan, -.infinity, 600] {
    profiles.record(seconds: invalid, key: key, condition: .normal)
}
expect(estimate(profiles) == nil, "invalid duration or suspension")
profiles.record(seconds: 1, key: key, condition: .normal)
expect(estimate(openProfiles()) == 1, "persist first timing immediately")
for seconds in 2...8 {
    profiles.record(seconds: Double(seconds), key: key, condition: .normal)
}
expect(estimate(openProfiles()) == 1, "batch writes")
profiles.flush()
expect(estimate(openProfiles()) == 8, "flush partial batch on exit")
profiles.record(seconds: 0.4, key: "inst-hq3", condition: .normal)
profiles.record(seconds: 1.5, key: "roformer/studio", condition: .normal)
profiles.record(seconds: 2, key: key, condition: .battery)
profiles.record(seconds: 4, key: key, condition: .constrained)
let reopened = openProfiles()
expect(estimate(reopened, "inst-hq3") == 0.4, "model")
expect(estimate(reopened, "roformer/studio") == 1.5, "plan")
expect(estimate(reopened, key, .battery) == 2, "battery")
expect(estimate(reopened, key, .constrained) == 4, "thermal/low power")
expect(estimate(reopened) == 8, "unconstrained")
expect(estimate(reopened, "inst-hq3", .battery) == nil, "isolated profiles")
profiles.record(seconds: 21, key: "slow", condition: .normal)
expect(estimate(profiles, "slow") == 8, "bound slow outliers")

for value in 1...24 {
    profiles.record(seconds: Double(value) / 10, key: key, condition: .normal)
}
expect(estimate(profiles) == 2.2, "p90 of most recent 24")
for _ in 1...24 {
    profiles.record(seconds: 0.4, key: key, condition: .normal)
}
profiles.record(seconds: 8, key: key, condition: .normal)
expect(estimate(profiles) == 0.4, "single spike")
advance(15)
profiles.record(seconds: 0.5, key: key, condition: .normal)
expect(estimate(openProfiles()) == 0.4, "periodic write")
advance(30 * 86400 - 15)
expect(estimate(profiles) == 0.5, "expiry applies per sample")
advance(15)
expect(estimate(profiles) == nil && estimate(openProfiles()) == nil, "expired history")
profiles.record(seconds: 1.75, key: key, condition: .normal)
advance(-10)
expect(estimate(profiles) == nil && estimate(openProfiles()) == nil, "clock rollback")
advance(20)

for i in 1...25 {
    advance(1)
    profiles.record(seconds: 1, key: "test-\(i)", condition: .normal)
}
let limited = openProfiles()
expect(estimate(limited, "test-1") == nil, "evict oldest profile")
expect((2...25).allSatisfy { estimate(limited, "test-\($0)") == 1 }, "keep newest profiles")
defaults.set(Data("bad plist".utf8), forKey: "liveBuffer.profiles.v1")
let recovered = openProfiles()
expect(estimate(recovered, "test-25") == nil, "corrupt data falls back to no prediction")

DispatchQueue.concurrentPerform(iterations: 160) { i in
    let id = "concurrent-\(i % 4)"
    recovered.record(seconds: Double(i % 4 + 1), key: id, condition: .normal)
    _ = recovered.estimate(key: id, condition: .normal)
    if i.isMultiple(of: 13) { recovered.flush() }
}
recovered.flush()
let final = openProfiles()
for i in 0..<4 {
    expect(estimate(final, "concurrent-\(i)") == Double(i + 1), "concurrent writer \(i)")
}
print("OK: \(checks) checks passed")

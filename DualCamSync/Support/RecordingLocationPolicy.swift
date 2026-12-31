import CoreLocation
import Foundation

/// A queued save may outlive both the recording and a location permission
/// change. Re-enabling location must never authorize an older take retroactively.
struct RecordingLocationPolicy {
    enum Request { case none, askPermission, locate }

    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    private(set) var accuracy: CLAccuracyAuthorization = .reducedAccuracy
    private(set) var enabled = false
    private(set) var generation = 0
    private var validSince = Date.distantPast

    var canUseLocation: Bool {
        enabled && (authorization == .authorizedWhenInUse || authorization == .authorizedAlways)
    }

    @discardableResult
    mutating func update(enabled: Bool, authorization: CLAuthorizationStatus,
                         accuracy: CLAccuracyAuthorization = .reducedAccuracy,
                         now: Date = Date()) -> Bool {
        guard self.enabled != enabled || self.authorization != authorization ||
                self.accuracy != accuracy else { return false }
        self.enabled = enabled
        self.authorization = authorization
        self.accuracy = accuracy
        generation += 1
        validSince = now
        return true
    }

    func request(explicit: Bool, captureReady: Bool) -> Request {
        guard captureReady else { return .none }
        if canUseLocation { return .locate }
        return explicit && enabled && authorization == .notDetermined ? .askPermission : .none
    }

    func permitted(_ location: CLLocation?, generation: Int, now: Date = Date()) -> CLLocation? {
        guard canUseLocation, generation == self.generation, let location,
              location.horizontalAccuracy >= 0, CLLocationCoordinate2DIsValid(location.coordinate),
              location.timestamp >= validSince, location.timestamp <= now,
              now.timeIntervalSince(location.timestamp) < 600 else { return nil }
        return location
    }
}

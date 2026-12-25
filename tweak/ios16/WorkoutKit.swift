import Foundation
import HealthKit

// WorkoutKit, for apps that send workouts to an Apple Watch. The framework is new in iOS 17, and classes of an app for iOS 18 have its
// types in their fields: without them the first use of such a class ends the app (Strava, at launch). Here workouts can be made, but
// no activity is supported and access is restricted, so none is ever sent. Compiled as a module of the framework's name, as DockKit is.
public enum WorkoutAlertMetric: Hashable, Sendable {
    case current, average
    public static var countPerMinute: UnitFrequency { UnitFrequency(symbol: "count/min", converter: UnitConverterLinear(coefficient: 1 / 60)) }
}

public protocol WorkoutAlert: Hashable, Sendable {
    var metric: WorkoutAlertMetric { get }
    func supports(activity: HKWorkoutActivityType, location: HKWorkoutSessionLocationType) -> Bool
}

public struct SpeedRangeAlert: WorkoutAlert {
    public var target: ClosedRange<Measurement<UnitSpeed>>
    public var metric: WorkoutAlertMetric
    public init(target: ClosedRange<Measurement<UnitSpeed>>, metric: WorkoutAlertMetric) { self.target = target; self.metric = metric }
    public func supports(activity: HKWorkoutActivityType, location: HKWorkoutSessionLocationType) -> Bool { false }
}

extension WorkoutAlert where Self == SpeedRangeAlert {
    public static func speed(_ range: ClosedRange<Double>, unit: UnitSpeed, metric: WorkoutAlertMetric = .current) -> Self {
        SpeedRangeAlert(target: Measurement(value: range.lowerBound, unit: unit)...Measurement(value: range.upperBound, unit: unit), metric: metric)
    }
}

public enum WorkoutGoal: Hashable, @unchecked Sendable {
    case open
    case distance(Double, UnitLength)
    case time(Double, UnitDuration)
    case energy(Double, UnitEnergy)
    case poolSwimDistanceWithTime(Measurement<UnitLength>, Measurement<UnitDuration>)
}

public struct WorkoutStep: Hashable, Sendable {
    public var goal: WorkoutGoal
    public var alert: (any WorkoutAlert)?
    public var displayName: String?
    public init(goal: WorkoutGoal = .open, alert: (any WorkoutAlert)? = nil) { self.init(goal: goal, alert: alert, displayName: nil) }
    public init(goal: WorkoutGoal = .open, alert: (any WorkoutAlert)? = nil, displayName: String? = nil) {
        self.goal = goal; self.alert = alert; self.displayName = displayName
    }
    public static func == (lhs: WorkoutStep, rhs: WorkoutStep) -> Bool {
        lhs.goal == rhs.goal && lhs.displayName == rhs.displayName && lhs.alert.map { AnyHashable($0) } == rhs.alert.map { AnyHashable($0) }
    }
    public func hash(into hasher: inout Hasher) { hasher.combine(goal); hasher.combine(displayName); hasher.combine(alert.map { AnyHashable($0) }) }
}

public struct IntervalStep: Hashable, Sendable {
    public enum Purpose: Hashable, Sendable { case work, recovery }
    public var purpose: Purpose
    public var step: WorkoutStep
    public init(_ purpose: Purpose, step: WorkoutStep) { self.purpose = purpose; self.step = step }
    public init(_ purpose: Purpose, goal: WorkoutGoal = .open, alert: (any WorkoutAlert)? = nil) { self.init(purpose, step: WorkoutStep(goal: goal, alert: alert)) }
}

public struct IntervalBlock: Hashable, Sendable {
    public var steps: [IntervalStep]
    public var iterations: Int
    public init(steps: [IntervalStep] = [], iterations: Int = 1) { self.steps = steps; self.iterations = iterations }
}

public struct CustomWorkout: Hashable, Sendable {
    public static func supportsActivity(_ activity: HKWorkoutActivityType) -> Bool { false }
    public static func supportsAlert(_ alert: any WorkoutAlert, activity: HKWorkoutActivityType, location: HKWorkoutSessionLocationType = .unknown) -> Bool { false }
    public static func supportsGoal(_ goal: WorkoutGoal, activity: HKWorkoutActivityType, location: HKWorkoutSessionLocationType = .unknown) -> Bool { false }
    public var activity: HKWorkoutActivityType
    public var location: HKWorkoutSessionLocationType
    public var displayName: String?
    public var warmup: WorkoutStep?
    public var blocks: [IntervalBlock]
    public var cooldown: WorkoutStep?
    public init(activity: HKWorkoutActivityType, location: HKWorkoutSessionLocationType = .unknown, displayName: String? = nil,
                warmup: WorkoutStep? = nil, blocks: [IntervalBlock] = [], cooldown: WorkoutStep? = nil) {
        self.activity = activity; self.location = location; self.displayName = displayName
        self.warmup = warmup; self.blocks = blocks; self.cooldown = cooldown
    }
}

public struct SingleGoalWorkout: Hashable, Sendable {
    public var activity: HKWorkoutActivityType
    public var location: HKWorkoutSessionLocationType
    public var swimmingLocation: HKWorkoutSwimmingLocationType
    public var goal: WorkoutGoal
}

public struct PacerWorkout: Hashable, Sendable {
    public var activity: HKWorkoutActivityType
    public var location: HKWorkoutSessionLocationType
    public var distance: Measurement<UnitLength>
    public var time: Measurement<UnitDuration>
}

public struct SwimBikeRunWorkout: Hashable, Sendable {
    public enum Activity: Hashable, Sendable {
        case swimming(HKWorkoutSwimmingLocationType)
        case cycling(HKWorkoutSessionLocationType)
        case running(HKWorkoutSessionLocationType)
    }
    public var activities: [Activity]
    public var displayName: String?
}

public struct WorkoutPlan: Hashable, Sendable, Identifiable {
    public enum Workout: Hashable, Sendable {
        case goal(SingleGoalWorkout)
        case custom(CustomWorkout)
        case pacer(PacerWorkout)
        case swimBikeRun(SwimBikeRunWorkout)
        public var activity: HKWorkoutActivityType {
            switch self {
            case .goal(let workout): return workout.activity
            case .custom(let workout): return workout.activity
            case .pacer(let workout): return workout.activity
            case .swimBikeRun: return .other
            }
        }
    }
    public var workout: Workout
    public var id: UUID
    public init(_ workout: Workout, id: UUID = UUID()) { self.workout = workout; self.id = id }
}

public struct ScheduledWorkoutPlan: Hashable, Sendable {
    public var plan: WorkoutPlan
    public var date: DateComponents
    public var complete: Bool
    public init(_ plan: WorkoutPlan, date: DateComponents) { self.plan = plan; self.date = date; complete = false }
}

public final class WorkoutScheduler: Sendable {
    public enum AuthorizationState: Int, Sendable { case notDetermined, restricted, denied, authorized }
    public static let shared = WorkoutScheduler()
    public static let maxAllowedScheduledWorkoutCount = 50
    public static var isSupported: Bool { false }
    init() {}

    public var authorizationState: AuthorizationState { get async { .restricted } }
    public func requestAuthorization() async -> AuthorizationState { .restricted }
    public var scheduledWorkouts: [ScheduledWorkoutPlan] { get async { [] } }
    public func schedule(_ workout: WorkoutPlan, at date: DateComponents) async {}
    public func remove(_ workout: WorkoutPlan, at date: DateComponents) async {}
    public func markComplete(_ workout: WorkoutPlan, at date: DateComponents) async {}
    public func removeAllWorkouts() async {}
}

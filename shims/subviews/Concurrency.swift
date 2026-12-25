import _Concurrency

// MARK: - Old ABI declarations (iOS 16 libswift_Concurrency)

@_silgen_name("$ss13withTaskGroup2of9returning4bodyq_xm_q_mq_ScGyxGzYaXEtYar0_lF")
func _enc_old_withTaskGroup<C: Sendable, R>(of: C.Type, returning: R.Type, body: (inout TaskGroup<C>) async -> R) async -> R

@_silgen_name("$ss21withThrowingTaskGroup2of9returning4bodyq_xm_q_mq_Scgyxs5Error_pGzYaKXEtYaKr0_lF")
func _enc_old_withThrowingTaskGroup<C: Sendable, R>(of: C.Type, returning: R.Type, body: (inout ThrowingTaskGroup<C, any Error>) async throws -> R) async throws -> R

@_silgen_name("$ss27withTaskCancellationHandler9operation8onCancelxxyYaKXE_yyYbXEtYaKlF")
func _enc_old_withTaskCancellationHandler<T>(operation: () async throws -> T, onCancel handler: @Sendable () -> Void) async throws -> T

// MARK: - Isolation overload backports

@_silgen_name("$ss13withTaskGroup2of9returning9isolation4bodyq_xm_q_mScA_pSgYiq_ScGyxGzYaXEtYas8SendableRzr0_lF")
public func _enc_withTaskGroup<C: Sendable, R>(
  of: C.Type = C.self,
  returning: R.Type = R.self,
  isolation: isolated (any Actor)? = #isolation,
  body: (inout TaskGroup<C>) async -> R
) async -> R {
  return await _enc_old_withTaskGroup(of: C.self, returning: R.self) { g in
    await body(&g)
  }
}

@_silgen_name("$ss21withThrowingTaskGroup2of9returning9isolation4bodyq_xm_q_mScA_pSgYiq_Scgyxs5Error_pGzYaKXEtYaKs8SendableRzr0_lF")
public func _enc_withThrowingTaskGroup<C: Sendable, R>(
  of: C.Type = C.self,
  returning: R.Type = R.self,
  isolation: isolated (any Actor)? = #isolation,
  body: (inout ThrowingTaskGroup<C, any Error>) async throws -> R
) async throws -> R {
  return try await _enc_old_withThrowingTaskGroup(of: C.self, returning: R.self) { g in
    try await body(&g)
  }
}

@_silgen_name("$ss27withTaskCancellationHandler9operation8onCancel9isolationxxyYaKXE_yyYbXEScA_pSgYitYaKlF")
public func _enc_withTaskCancellationHandler<T>(
  operation: () async throws -> T,
  onCancel handler: @Sendable () -> Void,
  isolation: isolated (any Actor)?
) async throws -> T {
  return try await _enc_old_withTaskCancellationHandler(operation: operation, onCancel: handler)
}

extension TaskGroup {
  @_silgen_name("$sScG4nextxSgyYaF")
  mutating func legacyNext() async -> Element?

  @_silgen_name("$sScG4next9isolationxSgScA_pSgYi_tYaF")
  public mutating func _enc_next(isolation: isolated (any Actor)?) async -> Element? {
    return await self.legacyNext()
  }

  @_silgen_name("$sScG22awaitAllRemainingTasks9isolationyScA_pSgYi_tYaF")
  public mutating func _enc_awaitAllRemainingTasks(isolation: isolated (any Actor)?) async {
    while true {
      guard await self.legacyNext() != nil else { return }
    }
  }
}

extension ThrowingTaskGroup where Failure == any Error {
  @_silgen_name("$sScg4nextxSgyYaKF")
  mutating func legacyNext() async throws -> Element?

  @_silgen_name("$sScg4next9isolationxSgScA_pSgYi_tYaKF")
  public mutating func _enc_next(isolation: isolated (any Actor)?) async throws -> Element? {
    return try await self.legacyNext()
  }
}

extension TaskGroup.Iterator {
  @_silgen_name("$sScG8IteratorV4nextxSgyYaF")
  mutating func legacyNext() async -> Element?

  @_silgen_name("$sScG8IteratorV4next9isolationxSgScA_pSgYi_tYaF")
  public mutating func _enc_next(isolation actor: isolated (any Actor)?) async -> Element? {
    return await self.legacyNext()
  }
}

// These two throw `Failure`, a generic type: the caller has a place for the error and reads it from there. Thrown the ordinary way it stayed
// in a register, and what the app took for the error was whatever that place held (Kiwi.com ended when a request took too long).
extension ThrowingTaskGroup.Iterator {
  @_silgen_name("$sScg8IteratorV4nextxSgyYaKF")
  mutating func legacyNext() async throws -> Element?

  @_silgen_name("$sScg8IteratorV4next9isolationxSgScA_pSgYi_tYaq_YKF")
  public mutating func _enc_next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
    do { return try await self.legacyNext() } catch { throw error as! Failure }
  }
}

extension AsyncStream.Iterator {
  @_silgen_name("$sScS8IteratorV4nextxSgyYaF")
  mutating func legacyNext() async -> Element?

  @_silgen_name("$sScS8IteratorV4next9isolationxSgScA_pSgYi_tYaF")
  public mutating func _enc_next(isolation actor: isolated (any Actor)?) async -> Element? {
    return await self.legacyNext()
  }
}

extension AsyncThrowingStream.Iterator {
  @_silgen_name("$sScs8IteratorV4nextxSgyYaKF")
  mutating func legacyNext() async throws -> Element?

  @_silgen_name("$sScs8IteratorV4next9isolationxSgScA_pSgYi_tYaq_YKF")
  public mutating func _enc_next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
    do { return try await self.legacyNext() } catch { throw error as! Failure }
  }
}

extension TaskLocal {
  @_silgen_name("$ss9TaskLocalC9withValue_9operation4file4lineqd__x_qd__yYaKXESSSutYaKlF")
  final func legacyValue<R>(_ value: Value, operation: () async throws -> R, file: String, line: UInt) async throws -> R

  @discardableResult
  @_silgen_name("$ss9TaskLocalC9withValue_9operation9isolation4file4lineqd__x_qd__yYaKXEScA_pSgYiSSSutYaKlF")
  public func _enc_withValue<R>(
    _ valueDuringOperation: Value,
    operation: () async throws -> R,
    isolation: isolated (any Actor)?,
    file: String = #fileID,
    line: UInt = #line
  ) async throws -> R {
    return try await self.legacyValue(valueDuringOperation, operation: operation, file: file, line: line)
  }
}

// next(isolation:) of two iterators, from iOS 18 on. They throw the stream's own type of error, which the caller has made room for.
// EncoreApps16 has them as plain `throws`: they leave that room as it was, and the caller takes what is there for the error.
// theos.py makes EncoreApps16 pass on these instead. As there, they call next(), which iOS 16 and 17 have.

extension AsyncThrowingStream.Iterator {
    @_silgen_name("$sScs8IteratorV4nextxSgyYaKF")
    mutating func oldNext() async throws -> Element?

    @_silgen_name("$sScs8IteratorV4next9isolationxSgScA_pSgYi_tYaq_YKF")
    public mutating func encoreNext(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
        let caught: any Error
        do { return try await oldNext() } catch { caught = error }
        throw caught as! Failure
    }
}

extension ThrowingTaskGroup.Iterator {
    @_silgen_name("$sScg8IteratorV4nextxSgyYaKF")
    mutating func oldNext() async throws -> Element?

    @_silgen_name("$sScg8IteratorV4next9isolationxSgScA_pSgYi_tYaq_YKF")
    public mutating func encoreNext(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
        let caught: any Error
        do { return try await oldNext() } catch { caught = error }
        throw caught as! Failure
    }
}

enum TestDeadline {
    /// Upper bound for polling a condition that a healthy run reaches on its own. Only a failing
    /// test ever waits this long. The parallel run's start-up burst has delayed a test's first
    /// scheduling and child start by more than seven seconds on an otherwise healthy Mac, so this
    /// must not be tuned to expected latency. Contract timing keeps its own explicit assertions.
    static let progress = Duration.seconds(30)
}

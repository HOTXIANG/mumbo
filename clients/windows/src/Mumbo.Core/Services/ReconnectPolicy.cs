namespace Mumbo.Core.Services;

/// <summary>
/// Capped exponential backoff policy with Full Jitter for weak-network voice reconnects.
/// </summary>
public sealed class ReconnectPolicy
{
    private readonly Func<double> _randomDouble;

    /// <summary>Default reconnect policy (500 ms base, 30 s cap, 10 attempts).</summary>
    public static ReconnectPolicy Default { get; } = new(
        baseDelay: TimeSpan.FromMilliseconds(500),
        maxDelay: TimeSpan.FromSeconds(30),
        maxAttempts: 10);

    public ReconnectPolicy(
        TimeSpan baseDelay,
        TimeSpan maxDelay,
        int maxAttempts = 10,
        Func<double>? randomDouble = null)
    {
        if (baseDelay <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(baseDelay), "Base delay must be positive.");
        }

        if (maxDelay < baseDelay)
        {
            throw new ArgumentOutOfRangeException(nameof(maxDelay), "Max delay must be greater than or equal to base delay.");
        }

        if (maxAttempts < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxAttempts), "Max attempts cannot be negative.");
        }

        BaseDelay = baseDelay;
        MaxDelay = maxDelay;
        MaxAttempts = maxAttempts;
        _randomDouble = randomDouble ?? Random.Shared.NextDouble;
    }

    public TimeSpan BaseDelay { get; }

    public TimeSpan MaxDelay { get; }

    public int MaxAttempts { get; }

    /// <summary>Returns whether another reconnect attempt is allowed for the zero-based attempt index.</summary>
    public bool ShouldRetry(int attempt) => attempt >= 0 && attempt < MaxAttempts;

    /// <summary>
    /// Computes the delay for a zero-based retry attempt using capped exponential backoff
    /// with Full Jitter: <c>rand(0, min(MaxDelay, BaseDelay * 2^attempt))</c>.
    /// </summary>
    public TimeSpan GetDelay(int attempt)
    {
        if (attempt < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(attempt), "Attempt index cannot be negative.");
        }

        double maxMs = MaxDelay.TotalMilliseconds;
        double baseMs = BaseDelay.TotalMilliseconds;
        double exponentialMs = attempt >= 63
            ? maxMs
            : baseMs * Math.Pow(2.0, attempt);
        double cappedMs = double.IsInfinity(exponentialMs) || exponentialMs > maxMs
            ? maxMs
            : exponentialMs;

        double sample = Math.Clamp(_randomDouble(), 0.0, 1.0);
        return TimeSpan.FromMilliseconds(sample * cappedMs);
    }
}

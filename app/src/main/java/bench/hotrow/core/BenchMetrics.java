package bench.hotrow.core;

import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import org.springframework.stereotype.Component;

/**
 * Application metrics. All tag combinations are registered up front so
 * that rate() sees zeros instead of missing series.
 */
@Component
public class BenchMetrics {

    public static final List<String> KINDS = List.of("hot", "cold");
    public static final List<String> OPS = List.of("change", "balance");
    /** Result of one @Version attempt: attempts / (applied + rejected) = attempts per finished op. */
    public static final List<String> ATTEMPT_RESULTS = List.of("applied", "rejected", "conflict", "lock_timeout", "other");

    private static final Duration[] SLO = {
            Duration.ofMillis(5), Duration.ofMillis(10), Duration.ofMillis(25), Duration.ofMillis(50),
            Duration.ofMillis(100), Duration.ofMillis(200), Duration.ofMillis(500),
            Duration.ofSeconds(1), Duration.ofSeconds(2), Duration.ofSeconds(5)};

    private final MeterRegistry registry;
    private final Map<String, Counter> ops = new ConcurrentHashMap<>();
    private final Map<String, Timer> timers = new ConcurrentHashMap<>();
    private final Map<String, Counter> attempts = new ConcurrentHashMap<>();
    private final Map<String, Counter> conflicts = new ConcurrentHashMap<>();
    private final Map<String, Counter> checkViolations = new ConcurrentHashMap<>();
    private final Map<String, AtomicInteger> bulkheadWaiting = new ConcurrentHashMap<>();
    private final Map<String, Timer> bulkheadWait = new ConcurrentHashMap<>();

    public BenchMetrics(MeterRegistry registry) {
        this.registry = registry;
        for (String kind : KINDS) {
            for (Outcome o : Outcome.values()) {
                if (o != Outcome.NOT_FOUND) {
                    opsCounter(kind, o);
                }
            }
            for (String op : OPS) {
                timer(kind, op);
            }
            for (String result : ATTEMPT_RESULTS) {
                optimisticAttempts(kind, result);
            }
            optimisticConflicts(kind);
            checkViolations(kind);
            bulkheadWaiting(kind);
            bulkheadWaitTimer(kind);
        }
    }

    public Counter opsCounter(String kind, Outcome outcome) {
        return ops.computeIfAbsent(kind + '|' + outcome.tag(), k -> Counter.builder("bench.ops")
                .description("Balance change operations by outcome")
                .tag("kind", kind).tag("outcome", outcome.tag())
                .register(registry));
    }

    public Timer timer(String kind, String op) {
        return timers.computeIfAbsent(kind + '|' + op, k -> Timer.builder("bench.op")
                .description("Server-side latency of one operation (all outcomes)")
                .tag("kind", kind).tag("op", op)
                .serviceLevelObjectives(SLO)
                .register(registry));
    }

    /** One @Version transaction attempt (first try or retry) by its result, see {@link #ATTEMPT_RESULTS}. */
    public Counter optimisticAttempts(String kind, String result) {
        return attempts.computeIfAbsent(kind + '|' + result, k -> Counter.builder("bench.optimistic.attempts")
                .description("@Version transaction attempts (first try + retries) by result")
                .tag("kind", kind).tag("result", result).register(registry));
    }

    /** Kept for compatibility: equals bench_optimistic_attempts_total{result="conflict"}. */
    public Counter optimisticConflicts(String kind) {
        return conflicts.computeIfAbsent(kind, k -> Counter.builder("bench.optimistic.conflicts")
                .description("@Version attempts that ended in an optimistic locking failure")
                .tag("kind", kind).register(registry));
    }

    /** Requests currently waiting for a bulkhead permit (modes queue and block; reject never waits). */
    public AtomicInteger bulkheadWaiting(String kind) {
        return bulkheadWaiting.computeIfAbsent(kind, k -> {
            AtomicInteger value = new AtomicInteger();
            Gauge.builder("bench.bulkhead.waiting", value, AtomicInteger::get)
                    .description("Requests waiting for a bulkhead permit")
                    .tag("kind", kind).register(registry);
            return value;
        });
    }

    /** Time from entering the bulkhead to getting a permit (or giving up: queue timeout / reject). */
    public Timer bulkheadWaitTimer(String kind) {
        return bulkheadWait.computeIfAbsent(kind, k -> Timer.builder("bench.bulkhead.wait")
                .description("Wait for a bulkhead permit (granted, timed out or rejected)")
                .tag("kind", kind)
                .serviceLevelObjectives(SLO)
                .register(registry));
    }

    public Counter checkViolations(String kind) {
        return checkViolations.computeIfAbsent(kind, k -> Counter.builder("bench.check.violations")
                .description("CHECK (balance >= 0) fired: the strategy itself let a negative balance through (bug)")
                .tag("kind", kind).register(registry));
    }

    public MeterRegistry registry() {
        return registry;
    }
}

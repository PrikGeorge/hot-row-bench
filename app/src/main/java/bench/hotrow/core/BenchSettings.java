package bench.hotrow.core;

import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

/**
 * Run-wide knobs (all come from BENCH_* via application.yml). Invalid values fail the start.
 */
@Component
public class BenchSettings {

    private static final Logger log = LoggerFactory.getLogger(BenchSettings.class);

    public static final List<String> LOCK_TIMEOUT_MODES = List.of("hint", "set-local", "session");
    public static final List<String> BULKHEAD_MODES = List.of("off", "reject", "queue", "block");
    public static final List<String> BULKHEAD_SCOPES = List.of("all", "debits");

    /**
     * BENCH_RETRY_ON_LOCK_TIMEOUT, read by {@code OptimisticRetryPredicate}: the retry interceptor
     * instantiates the predicate class itself, a static is the simplest way to hand it the flag.
     */
    private static volatile boolean retryOnLockTimeoutFlag;

    private final String strategy;
    private final long hotWalletId;
    private final int lockTimeoutMs;
    private final String lockTimeoutMode;
    private final int statementTimeoutMs;
    private final int txTimeoutS;
    private final String bulkhead;
    private final int bulkheadLimit;
    private final String bulkheadScope;
    private final long bulkheadWaitMs;
    private final boolean retryOnLockTimeout;

    public BenchSettings(@Value("${bench.strategy}") String strategy,
                         @Value("${bench.hot-wallet-id}") long hotWalletId,
                         @Value("${bench.lock-timeout-ms}") int lockTimeoutMs,
                         @Value("${bench.lock-timeout-mode}") String lockTimeoutMode,
                         @Value("${bench.statement-timeout-ms}") int statementTimeoutMs,
                         @Value("${bench.tx-timeout-s}") int txTimeoutS,
                         @Value("${bench.bulkhead.mode}") String bulkhead,
                         @Value("${bench.bulkhead.limit}") int bulkheadLimit,
                         @Value("${bench.bulkhead.scope}") String bulkheadScope,
                         @Value("${bench.bulkhead.wait-ms}") long bulkheadWaitMs,
                         @Value("${bench.retry.on-lock-timeout}") boolean retryOnLockTimeout) {
        this.strategy = strategy.trim();
        this.hotWalletId = hotWalletId;
        this.lockTimeoutMs = lockTimeoutMs;
        this.lockTimeoutMode = lockTimeoutMode.trim();
        this.statementTimeoutMs = statementTimeoutMs;
        this.txTimeoutS = txTimeoutS;
        this.bulkhead = bulkhead.trim();
        this.bulkheadLimit = bulkheadLimit;
        this.bulkheadScope = bulkheadScope.trim();
        this.bulkheadWaitMs = bulkheadWaitMs;
        this.retryOnLockTimeout = retryOnLockTimeout;
        if (!LOCK_TIMEOUT_MODES.contains(this.lockTimeoutMode)) {
            throw new IllegalStateException("BENCH_LOCK_TIMEOUT_MODE must be one of " + LOCK_TIMEOUT_MODES
                    + ", got '" + lockTimeoutMode + "'");
        }
        if (!BULKHEAD_MODES.contains(this.bulkhead)) {
            throw new IllegalStateException("BENCH_BULKHEAD must be one of " + BULKHEAD_MODES
                    + ", got '" + bulkhead + "'");
        }
        if (!BULKHEAD_SCOPES.contains(this.bulkheadScope)) {
            throw new IllegalStateException("BENCH_BULKHEAD_SCOPE must be one of " + BULKHEAD_SCOPES
                    + ", got '" + bulkheadScope + "'");
        }
        if (lockTimeoutMs <= 0 || bulkheadLimit <= 0) {
            throw new IllegalStateException("BENCH_LOCK_TIMEOUT_MS, BENCH_BULKHEAD_LIMIT must be > 0");
        }
        if (statementTimeoutMs < 0 || txTimeoutS < 0 || bulkheadWaitMs < 0) {
            throw new IllegalStateException("BENCH_STATEMENT_TIMEOUT_MS, BENCH_TX_TIMEOUT_S, BENCH_BULKHEAD_WAIT_MS must be >= 0");
        }
        retryOnLockTimeoutFlag = retryOnLockTimeout;
        log.info("bench: strategy={} hotWalletId={} lockTimeout={}ms mode={} statementTimeout={}ms txTimeout={}"
                        + " bulkhead={}/limit={}/scope={}/wait={}ms retryOnLockTimeout={}",
                this.strategy, hotWalletId, lockTimeoutMs, this.lockTimeoutMode, statementTimeoutMs,
                txTimeoutS == 0 ? "off" : txTimeoutS + "s", this.bulkhead, bulkheadLimit, this.bulkheadScope,
                bulkheadWaitMs, retryOnLockTimeout);
    }

    public String strategy() { return strategy; }
    public long hotWalletId() { return hotWalletId; }
    public int lockTimeoutMs() { return lockTimeoutMs; }
    public String lockTimeoutMode() { return lockTimeoutMode; }
    public int statementTimeoutMs() { return statementTimeoutMs; }
    /** 0 = no Spring transaction timeout (the default; statement_timeout bounds every statement). */
    public int txTimeoutS() { return txTimeoutS; }
    public String bulkhead() { return bulkhead; }
    public int bulkheadLimit() { return bulkheadLimit; }
    public String bulkheadScope() { return bulkheadScope; }
    public long bulkheadWaitMs() { return bulkheadWaitMs; }
    public boolean retryOnLockTimeout() { return retryOnLockTimeout; }

    public static boolean retryOnLockTimeoutFlag() { return retryOnLockTimeoutFlag; }

    public String kind(long id) {
        return id == hotWalletId ? "hot" : "cold";
    }
}

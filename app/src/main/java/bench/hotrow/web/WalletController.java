package bench.hotrow.web;

import java.util.LinkedHashMap;
import java.util.Map;

import bench.hotrow.bulkhead.Bulkheads;
import bench.hotrow.core.BalanceStrategy;
import bench.hotrow.core.BenchMetrics;
import bench.hotrow.core.BenchSettings;
import bench.hotrow.core.ErrorClassifier;
import bench.hotrow.core.ErrorClassifier.Classification;
import bench.hotrow.core.OpResult;
import bench.hotrow.core.Outcome;
import bench.hotrow.core.RateLimitedLog;
import io.micrometer.core.instrument.Timer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

/**
 * HTTP contract (identical for every strategy):
 * 200 applied, 409 insufficient_funds, 503 guaranteed-not-applied, 500 unknown.
 */
@RestController
public class WalletController {

    private static final Logger log = LoggerFactory.getLogger(WalletController.class);
    private final RateLimitedLog unknownLog = new RateLimitedLog(log, 5_000);
    private final RateLimitedLog checkLog = new RateLimitedLog(log, 5_000);

    public record OpRequest(Long amount) {}

    private final BalanceStrategy strategy;
    private final Bulkheads bulkheads;
    private final BenchSettings settings;
    private final BenchMetrics metrics;

    public WalletController(BalanceStrategy strategy, Bulkheads bulkheads, BenchSettings settings, BenchMetrics metrics) {
        this.strategy = strategy;
        this.bulkheads = bulkheads;
        this.settings = settings;
        this.metrics = metrics;
        log.info("bench: active strategy bean {}", strategy.getClass().getName());
    }

    @PostMapping("/wallets/{id}/ops")
    public ResponseEntity<Map<String, Object>> change(@PathVariable("id") long id, @RequestBody OpRequest request) {
        if (request == null || request.amount() == null) {
            return ResponseEntity.badRequest().body(body(false, "error", "bad_request"));
        }
        long amount = request.amount();
        String kind = settings.kind(id);
        Timer.Sample sample = Timer.start(metrics.registry());
        Outcome outcome = Outcome.UNKNOWN;
        try {
            OpResult result = bulkheads.call(id, amount, () -> strategy.change(id, amount));
            outcome = switch (result.status()) {
                case APPLIED -> Outcome.APPLIED;
                case INSUFFICIENT_FUNDS -> Outcome.REJECTED;
                case NOT_FOUND -> Outcome.NOT_FOUND;
            };
            return switch (outcome) {
                case APPLIED -> ResponseEntity.ok(body(true, "balance", result.balance()));
                default -> ResponseEntity.status(outcome.status()).body(body(false, "error", outcome.error()));
            };
        } catch (RuntimeException e) {
            Classification c = ErrorClassifier.classify(e);
            outcome = c.outcome();
            if (c.checkViolation()) {
                metrics.checkViolations(kind).increment();
                checkLog.error("CHECK (balance >= 0) violated: strategy " + settings.strategy()
                        + " let a negative balance reach the database (wallet " + id + ", amount " + amount + ")", e);
            } else if (outcome == Outcome.UNKNOWN) {
                unknownLog.error("Unclassified failure on wallet " + id + " amount " + amount, e);
            }
            Boolean applied = outcome == Outcome.UNKNOWN ? null : Boolean.FALSE;
            return ResponseEntity.status(outcome.status()).body(body(applied, "error", outcome.error()));
        } finally {
            sample.stop(metrics.timer(kind, "change"));
            metrics.opsCounter(kind, outcome).increment();
        }
    }

    @GetMapping("/wallets/{id}/balance")
    public ResponseEntity<Map<String, Object>> balance(@PathVariable("id") long id) {
        String kind = settings.kind(id);
        Timer.Sample sample = Timer.start(metrics.registry());
        try {
            Long balance = strategy.balance(id);
            if (balance == null) {
                return ResponseEntity.status(404).body(Map.of("error", "not_found"));
            }
            Map<String, Object> body = new LinkedHashMap<>();
            body.put("balance", balance);
            return ResponseEntity.ok(body);
        } catch (RuntimeException e) {
            Outcome outcome = ErrorClassifier.classify(e).outcome();
            if (outcome == Outcome.UNKNOWN || outcome == Outcome.REJECTED) {
                unknownLog.error("Balance read failed on wallet " + id, e);
                outcome = Outcome.UNKNOWN;
            }
            return ResponseEntity.status(outcome.status()).body(Map.of("error", outcome.error()));
        } finally {
            sample.stop(metrics.timer(kind, "balance"));
        }
    }

    private static Map<String, Object> body(Boolean applied, String key, Object value) {
        Map<String, Object> body = new LinkedHashMap<>(); // keeps nulls: {"applied":null,...}
        body.put("applied", applied);
        body.put(key, value);
        return body;
    }
}

package bench.hotrow.core;

/**
 * One way to change a wallet balance. Exactly one implementation is active per run
 * (selected by the Spring profile named after BENCH_STRATEGY).
 */
public interface BalanceStrategy {

    /** Applies {@code amount} (positive = credit, negative = debit) unless the balance would go negative. */
    OpResult change(long id, long amount);

    /** Current balance without taking any lock; {@code null} if the wallet does not exist. */
    Long balance(long id);
}

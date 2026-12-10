package bench.hotrow.core;

/**
 * Business result of a change. Technical failures are exceptions, classified by
 * {@link ErrorClassifier}.
 *
 * @param status  what happened
 * @param balance new balance when known (null for ledger credits: nobody computes it)
 */
public record OpResult(Status status, Long balance) {

    public enum Status { APPLIED, INSUFFICIENT_FUNDS, NOT_FOUND }

    private static final OpResult INSUFFICIENT = new OpResult(Status.INSUFFICIENT_FUNDS, null);
    private static final OpResult MISSING = new OpResult(Status.NOT_FOUND, null);

    public static OpResult applied(Long balance) {
        return new OpResult(Status.APPLIED, balance);
    }

    public static OpResult insufficientFunds() {
        return INSUFFICIENT;
    }

    public static OpResult notFound() {
        return MISSING;
    }
}

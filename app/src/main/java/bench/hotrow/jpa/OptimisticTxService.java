package bench.hotrow.jpa;

import java.time.Instant;

import bench.hotrow.core.OpResult;
import org.springframework.context.annotation.Profile;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * One optimistic attempt = one transaction: findById, check in Java, change, commit. The
 * {@code ... where id=? and version=?} UPDATE runs at commit (flush); when it hits 0 rows the
 * transaction proxy throws ObjectOptimisticLockingFailureException out of commit, i.e. out of
 * this bean, where the retry proxy of {@link OptimisticStrategy} sees it. The losing UPDATE
 * first waits for the winner's row lock (READ COMMITTED), bounded by the session lock_timeout.
 * No transaction timeout unless BENCH_TX_TIMEOUT_S &gt; 0 (see SessionTimeouts).
 */
@Service
@Profile("optimistic")
public class OptimisticTxService {

    private final VersionedWalletRepository repository;

    public OptimisticTxService(VersionedWalletRepository repository) {
        this.repository = repository;
    }

    @Transactional
    public OpResult applyOnce(long id, long amount) {
        VersionedWallet wallet = repository.findById(id).orElse(null);
        if (wallet == null) {
            return OpResult.notFound();
        }
        long newBalance = wallet.getBalance() + amount;
        if (newBalance < 0) {
            return OpResult.insufficientFunds();
        }
        wallet.setBalance(newBalance);
        wallet.setUpdatedAt(Instant.now());
        return OpResult.applied(newBalance);
    }
}

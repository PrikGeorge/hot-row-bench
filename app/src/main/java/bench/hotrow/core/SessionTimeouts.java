package bench.hotrow.core;

import com.zaxxer.hikari.HikariDataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.context.EnvironmentAware;
import org.springframework.core.env.Environment;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.AbstractPlatformTransactionManager;

/**
 * Server-side timeouts, identical for every strategy.
 *
 * <p><b>Session options.</b> pgJDBC "options" go into the startup packet of every physical
 * connection: zero round trips per operation, no statement, no transaction. One string
 * {@code -c lock_timeout=Nms -c statement_timeout=Mms}:
 * <ul>
 *   <li>{@code statement_timeout = BENCH_STATEMENT_TIMEOUT_MS} (default 5000, 0 = not set) for
 *       ALL strategies: the server cancels the statement itself (SQLState 57014, outcome
 *       {@code tx_timeout}) - no client timer, no CancelRequest connection, unlike
 *       {@code @Transactional(timeout)} which pgJDBC implements as setQueryTimeout.</li>
 *   <li>{@code lock_timeout = BENCH_LOCK_TIMEOUT_MS} with BENCH_LOCK_TIMEOUT_MODE=session (the
 *       default) for ALL strategies: all of them wait on the same row lock (FOR UPDATE, the
 *       UPDATE of @Version, the atomic UPDATE, the advisory lock of the ledger debit), so all get
 *       the same bound and the same definitive 503 lock_timeout. {@code ledger} always gets it.
 *       Modes hint / set-local exist to show what the JPA-standard ways cost (pessimistic* only).</li>
 * </ul>
 * Hikari connection-init-sql would not do: with auto-commit=false and isolateInternalQueries=false
 * it leaves the SET in an open transaction that may be rolled back (SET is transactional).
 * The pool starts lazily (first getConnection), so setting it before initialization is safe.
 *
 * <p><b>Spring transaction timeout.</b> BENCH_TX_TIMEOUT_S=0 (default): transactions have no
 * timeout. &gt;0 (experiments only): it becomes the transaction manager's default timeout, i.e.
 * the old {@code @Transactional(timeout)} behaviour (Hibernate/JDBC setQueryTimeout per statement)
 * for every transaction of the JPA strategies. The JDBC strategies run no Spring transactions.
 */
@Component
public class SessionTimeouts implements BeanPostProcessor, EnvironmentAware {

    private static final Logger log = LoggerFactory.getLogger(SessionTimeouts.class);

    private Environment env;

    @Override
    public void setEnvironment(Environment environment) {
        this.env = environment;
    }

    @Override
    public Object postProcessBeforeInitialization(Object bean, String beanName) {
        if (bean instanceof HikariDataSource ds) {
            String options = options(env);
            if (!options.isEmpty()) {
                ds.addDataSourceProperty("options", options);
            }
            log.info("bench: session options via pgJDBC options='{}'", options);
        }
        if (bean instanceof AbstractPlatformTransactionManager tm) {
            int s = Integer.parseInt(env.getProperty("bench.tx-timeout-s", "0").trim());
            if (s > 0) {
                tm.setDefaultTimeout(s);
                log.info("bench: Spring transaction timeout {} s on {}", s, tm.getClass().getSimpleName());
            } else {
                log.info("bench: no Spring transaction timeout ({}), statement_timeout bounds every statement",
                        tm.getClass().getSimpleName());
            }
        }
        return bean;
    }

    static String options(Environment env) {
        String strategy = env.getProperty("bench.strategy", "atomic").trim();
        String mode = env.getProperty("bench.lock-timeout-mode", "session").trim();
        int lockMs = Integer.parseInt(env.getProperty("bench.lock-timeout-ms", "3000").trim());
        int stmtMs = Integer.parseInt(env.getProperty("bench.statement-timeout-ms", "5000").trim());
        StringBuilder sb = new StringBuilder();
        if (strategy.equals("ledger") || mode.equals("session")) {
            sb.append("-c lock_timeout=").append(lockMs).append("ms");
        }
        if (stmtMs > 0) {
            if (!sb.isEmpty()) {
                sb.append(' ');
            }
            sb.append("-c statement_timeout=").append(stmtMs).append("ms");
        }
        return sb.toString();
    }
}

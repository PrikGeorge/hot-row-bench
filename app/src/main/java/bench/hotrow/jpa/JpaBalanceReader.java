package bench.hotrow.jpa;

import jakarta.persistence.EntityManager;
import jakarta.persistence.PersistenceContext;
import org.springframework.context.annotation.Profile;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

/**
 * GET /balance for the JPA strategies: a scalar JPQL query (no entity in the persistence
 * context, no lock) in a read-only transaction. The pool is auto-commit=false, so a read
 * outside a transaction would leave the connection "idle in transaction" until Hikari rolls it
 * back on return; a read-only transaction ends with a cheap COMMIT instead.
 */
@Component
@Profile("jpa")
public class JpaBalanceReader {

    @PersistenceContext
    private EntityManager em;

    @Transactional(readOnly = true)
    public Long balance(long id) {
        var rows = em.createQuery("select w.balance from PlainWallet w where w.id = :id", Long.class)
                .setParameter("id", id)
                .getResultList();
        return rows.isEmpty() ? null : rows.getFirst();
    }
}

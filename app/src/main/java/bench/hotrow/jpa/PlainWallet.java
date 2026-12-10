package bench.hotrow.jpa;

import java.time.Instant;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.Id;
import jakarta.persistence.Table;

/**
 * The wallet row as the pessimistic camp maps it: no {@code @Version}, so the UPDATE that dirty
 * checking produces on commit is {@code update wallet set balance=?, updated_at=? where id=?}
 * and does not touch the version column.
 */
@Entity(name = "PlainWallet")
@Table(name = "wallet")
public class PlainWallet {

    @Id
    private Long id;

    @Column(name = "balance", nullable = false)
    private long balance;

    @Column(name = "updated_at", nullable = false)
    private Instant updatedAt;

    protected PlainWallet() {}

    public Long getId() { return id; }
    public long getBalance() { return balance; }
    public void setBalance(long balance) { this.balance = balance; }
    public Instant getUpdatedAt() { return updatedAt; }
    public void setUpdatedAt(Instant updatedAt) { this.updatedAt = updatedAt; }
}

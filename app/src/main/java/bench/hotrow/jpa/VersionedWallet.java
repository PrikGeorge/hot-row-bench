package bench.hotrow.jpa;

import java.time.Instant;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.Id;
import jakarta.persistence.Table;
import jakarta.persistence.Version;

/**
 * The same wallet row as the JPA (optimistic) camp maps it: {@code @Version} makes dirty
 * checking emit {@code update wallet set balance=?, updated_at=?, version=? where id=? and version=?}.
 */
@Entity(name = "VersionedWallet")
@Table(name = "wallet")
public class VersionedWallet {

    @Id
    private Long id;

    @Column(name = "balance", nullable = false)
    private long balance;

    @Version
    @Column(name = "version", nullable = false)
    private long version;

    @Column(name = "updated_at", nullable = false)
    private Instant updatedAt;

    protected VersionedWallet() {}

    public Long getId() { return id; }
    public long getBalance() { return balance; }
    public void setBalance(long balance) { this.balance = balance; }
    public long getVersion() { return version; }
    public Instant getUpdatedAt() { return updatedAt; }
    public void setUpdatedAt(Instant updatedAt) { this.updatedAt = updatedAt; }
}

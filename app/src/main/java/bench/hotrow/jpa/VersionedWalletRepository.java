package bench.hotrow.jpa;

import org.springframework.data.jpa.repository.JpaRepository;

/** Plain Spring Data repository: {@code findById} + dirty checking is the JPA-camp standard. */
public interface VersionedWalletRepository extends JpaRepository<VersionedWallet, Long> {
}

package bench.hotrow.jpa;

import bench.hotrow.core.BenchSettings;
import bench.hotrow.jpa.PessimisticStrategy.LockSql;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Profile;

/** One pessimistic bean per profile; {@code @Transactional} on the class is proxied as usual. */
@Configuration(proxyBeanMethods = false)
@Profile("jpa")
public class PessimisticConfig {

    @Bean
    @Profile("pessimistic")
    PessimisticStrategy pessimisticStrategy(BenchSettings settings, JpaBalanceReader reader) {
        return new PessimisticStrategy(LockSql.JPA_PESSIMISTIC_WRITE, settings, reader);
    }

    @Bean
    @Profile("pessimistic-nokey")
    PessimisticStrategy pessimisticNoKeyStrategy(BenchSettings settings, JpaBalanceReader reader) {
        return new PessimisticStrategy(LockSql.NATIVE_FOR_NO_KEY_UPDATE, settings, reader);
    }

    @Bean
    @Profile("pessimistic-forupdate")
    PessimisticStrategy pessimisticForUpdateStrategy(BenchSettings settings, JpaBalanceReader reader) {
        return new PessimisticStrategy(LockSql.NATIVE_FOR_UPDATE, settings, reader);
    }
}

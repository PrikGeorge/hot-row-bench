package bench.hotrow;

import java.util.List;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.resilience.annotation.EnableResilientMethods;
import org.springframework.scheduling.annotation.EnableScheduling;

/**
 * One wallet row, one strategy per run. The strategy (BENCH_STRATEGY) becomes a Spring
 * profile; profile groups in application.yml map it to the pool flavour:
 * "jpa" (auto-commit=false + provider_disables_autocommit) or "jdbc" (auto-commit=true,
 * no Hibernate at all).
 */
@SpringBootApplication
@EnableResilientMethods
@EnableScheduling
public class HotRowBenchApplication {

    public static final List<String> JPA_STRATEGIES =
            List.of("pessimistic", "pessimistic-nokey", "pessimistic-forupdate", "optimistic");
    public static final List<String> JDBC_STRATEGIES =
            List.of("atomic", "ledger", "ledger-running");

    public static void main(String[] args) {
        String strategy = System.getenv().getOrDefault("BENCH_STRATEGY", "atomic").trim();
        if (!JPA_STRATEGIES.contains(strategy) && !JDBC_STRATEGIES.contains(strategy)) {
            throw new IllegalStateException("Unknown BENCH_STRATEGY='" + strategy + "', expected one of "
                    + JPA_STRATEGIES + " or " + JDBC_STRATEGIES);
        }
        SpringApplication app = new SpringApplication(HotRowBenchApplication.class);
        app.setAdditionalProfiles(strategy);
        app.run(args);
    }
}

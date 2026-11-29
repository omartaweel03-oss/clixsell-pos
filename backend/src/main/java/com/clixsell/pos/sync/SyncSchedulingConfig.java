package com.clixsell.pos.sync;

import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;

/** The uploader's schedule (clixsell.sync.scheduler=false turns it off; tests call runOnce directly). */
@Configuration
@EnableScheduling
@ConditionalOnProperty(name = "clixsell.sync.scheduler", havingValue = "true", matchIfMissing = true)
public class SyncSchedulingConfig {
}

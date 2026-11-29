package com.clixsell.pos.backup;

import jakarta.annotation.PreDestroy;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.io.IOException;
import java.nio.channels.FileChannel;
import java.nio.channels.FileLock;
import java.nio.channels.OverlappingFileLockException;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;

/**
 * M5.3: while the store server runs it holds an operating-system lock on {@code <database>.server-lock}; the
 * system releases it when the process ends, even after a crash. The offline restore tool takes the same lock and
 * refuses when it cannot — an idle server holds no SQLite lock, so the database alone cannot show it is in use.
 * Not taking the lock (e.g. a second test context in the same JVM) only logs a warning: start-up is unchanged.
 */
@Component
public class ServerProcessLock {

    private static final Logger log = LoggerFactory.getLogger(ServerProcessLock.class);
    private FileChannel channel;
    private FileLock lock;

    public ServerProcessLock(@Value("${spring.datasource.url:}") String url) {
        Path db = com.clixsell.pos.config.DatabaseLocationGuard.sqliteFileOf(url);
        if (db == null) return;
        try {
            channel = FileChannel.open(lockFile(db), StandardOpenOption.CREATE, StandardOpenOption.WRITE);
            lock = channel.tryLock();
            if (lock == null) log.warn("Another process holds {}: is a second server using this database?", lockFile(db));
        } catch (IOException | OverlappingFileLockException e) {
            log.warn("Could not take the server lock {}: {}", lockFile(db), e.getClass().getSimpleName());
        }
    }

    public static Path lockFile(Path db) {
        return db.resolveSibling(db.getFileName() + ".server-lock");
    }

    public boolean held() {
        return lock != null && lock.isValid();
    }

    @PreDestroy
    void release() {
        try {
            if (lock != null) lock.release();
            if (channel != null) channel.close();
        } catch (IOException ignored) {
            // the system releases it when the process ends anyway
        }
    }
}

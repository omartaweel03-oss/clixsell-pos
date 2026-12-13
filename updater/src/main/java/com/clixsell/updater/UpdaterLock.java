package com.clixsell.updater;

import java.io.IOException;
import java.nio.channels.FileChannel;
import java.nio.channels.FileLock;
import java.nio.channels.OverlappingFileLockException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;

/**
 * Only one updater at a time per computer: an OS file lock on updates/updater.lock. The OS releases it when the
 * process ends (also after a crash or power failure), so a stale lock can never block updates forever.
 */
public final class UpdaterLock implements AutoCloseable {

    public static final class AlreadyRunning extends Exception {
        AlreadyRunning() {
            super("another ClixSell updater is already running on this computer");
        }

        AlreadyRunning(String detail) {
            super(detail);
        }
    }

    private final FileChannel channel;
    private final FileLock lock;

    private UpdaterLock(FileChannel channel, FileLock lock) {
        this.channel = channel;
        this.lock = lock;
    }

    public static UpdaterLock acquire(Path file) throws IOException, AlreadyRunning {
        Files.createDirectories(file.getParent());
        FileChannel ch;
        try {
            ch = FileChannel.open(file, StandardOpenOption.CREATE, StandardOpenOption.WRITE);
        } catch (java.nio.file.AccessDeniedException e) {
            throw e;
        } catch (java.nio.file.FileSystemException e) {
            // Windows: ClixSell setup holds the file without sharing while it installs (M-03)
            throw new AlreadyRunning("the update lock is held by another program (ClixSell setup?): " + e.getReason());
        }
        FileLock l;
        try {
            l = ch.tryLock();
        } catch (OverlappingFileLockException e) {
            l = null;
        }
        if (l == null) {
            ch.close();
            throw new AlreadyRunning();
        }
        return new UpdaterLock(ch, l);
    }

    @Override
    public void close() throws IOException {
        try {
            lock.release();
        } finally {
            channel.close();
        }
    }
}

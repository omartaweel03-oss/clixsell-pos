package com.clixsell.updater;

/**
 * Decides whether a VERIFIED manifest may be installed on this computer: anti-replay (sequence), anti-downgrade
 * (build and schema), compatibility (minimum installed build, minimum updater version) and, for cashier computers,
 * the store server must already run a compatible build.
 */
public final class UpdatePolicy {

    /** Version of the update logic itself; a release that needs a newer updater says so (minUpdaterVersion). */
    public static final int UPDATER_VERSION = 1;

    public enum Decision { NO_UPDATE, INSTALL }

    private UpdatePolicy() {
    }

    /**
     * @param lastSequence highest manifest sequence ever accepted on this computer (0 = none)
     * @param serverBuild  cashier computers: the build the store server reports; null = unknown
     */
    public static Decision decide(ReleaseManifest m, InstalledState installed, long lastSequence, Integer serverBuild)
            throws UpdateRejected {
        if (m.build() == installed.build() && m.versionDir().equals(installed.versionDir())) return Decision.NO_UPDATE;
        if (m.build() <= installed.build()) {
            throw new UpdateRejected(UpdateRejected.Code.DOWNGRADE, "build " + m.build() + " is not newer than the installed " + installed.build());
        }
        if (m.sequence() <= lastSequence) {
            throw new UpdateRejected(UpdateRejected.Code.REPLAY, "sequence " + m.sequence() + " was already superseded by " + lastSequence);
        }
        if (m.schema() < installed.schema()) {
            throw new UpdateRejected(UpdateRejected.Code.SCHEMA_DOWNGRADE, "schema V" + m.schema() + " is older than the installed V" + installed.schema());
        }
        if (installed.build() < m.minInstalledBuild()) {
            throw new UpdateRejected(UpdateRejected.Code.INCOMPATIBLE_FROM_BUILD, "needs at least build " + m.minInstalledBuild()
                    + " installed first (this computer has " + installed.build() + ")");
        }
        if (UPDATER_VERSION < m.minUpdaterVersion()) {
            throw new UpdateRejected(UpdateRejected.Code.UPDATER_TOO_OLD, "needs updater " + m.minUpdaterVersion());
        }
        if (installed.mode().equals("cashier") && (serverBuild == null || serverBuild < m.minServerBuildForClients())) {
            throw new UpdateRejected(UpdateRejected.Code.WAIT_FOR_SERVER, "the store server must run build "
                    + m.minServerBuildForClients() + " or newer first (reports " + serverBuild + ")");
        }
        return Decision.INSTALL;
    }
}

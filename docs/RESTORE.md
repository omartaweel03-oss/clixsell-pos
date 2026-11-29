# Restoring a backup (offline tool)

Tested only on disposable databases. Restoring an operational database needs its own management approval.

1. Settings → Backup (System Admin): create a backup, or download a listed one.
2. **Stop the store server.** The tool refuses while the server runs (the server holds `<database>.server-lock`
   for its whole life; an idle server holds no database lock, so this lock is what shows it is running).
3. See what it will do (changes nothing):

   ```
   java -jar clixsell-backend.jar restore --database clixsell.db --backup backups/clixsell-backup-….db
   ```
4. Restore: the same command with `--yes`.
   * The current database is kept, checked, as `clixsell-before-restore-<time>.db` (never deleted by the tool).
   * The backup must pass the integrity check, be a ClixSell database and not be newer than the program.
   * The replacement is one file move after the copy was checked.
5. Start the store server. An older backup is migrated as usual (with its own backup first).

## Central synchronization after a restore

The restored outbox reuses event numbers the central server may already hold. The tool therefore starts a **new
synchronization epoch** (higher than before) and switches synchronization **off**. The central server refuses the
new epoch (`EPOCH_MISMATCH`) instead of mixing two histories. Linking the epochs is a manual decision of the central
administrator; only then may a System Admin enable synchronization again.

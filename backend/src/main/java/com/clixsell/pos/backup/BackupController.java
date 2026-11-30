package com.clixsell.pos.backup;

import org.springframework.http.HttpStatus;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.ResponseStatus;
import org.springframework.web.bind.annotation.RestController;

/**
 * Database backups – System Admin only (the whole /api/admin/** path is
 * SYSTEM_ADMIN in SecurityConfig). The database holds every store, so Store
 * Admins and Cashiers never reach it.
 * <pre>
 * GET  /api/admin/backups   the backup folder and its backups (name, size, date)
 * POST /api/admin/backups   create a backup now, checked with PRAGMA integrity_check
 * GET  /api/admin/backups/{name}/download   one listed backup file (M5.3, approval A7)
 * </pre>
 * There is no upload, delete or restore through the API: restoring is the offline tool (server stopped).
 */
@RestController
@RequestMapping("/api/admin/backups")
public class BackupController {

    private final BackupService backups;

    public BackupController(BackupService backups) {
        this.backups = backups;
    }

    @GetMapping
    public BackupList list() {
        return backups.list();
    }

    @PostMapping
    @ResponseStatus(HttpStatus.CREATED)
    public BackupInfo create() {
        return backups.create();
    }

    @GetMapping("/{name}/download")
    public org.springframework.http.ResponseEntity<org.springframework.core.io.Resource> download(
            @org.springframework.web.bind.annotation.PathVariable String name,
            @org.springframework.security.core.annotation.AuthenticationPrincipal com.clixsell.pos.auth.CurrentUser user) {
        java.nio.file.Path file = backups.locate(name);
        org.slf4j.LoggerFactory.getLogger(BackupController.class).info("Backup {} downloaded by {}", file.getFileName(), user.username());
        return org.springframework.http.ResponseEntity.ok()
                .header(org.springframework.http.HttpHeaders.CONTENT_DISPOSITION, "attachment; filename=\"" + file.getFileName() + "\"")
                .header(org.springframework.http.HttpHeaders.CACHE_CONTROL, "no-store")
                .contentType(org.springframework.http.MediaType.APPLICATION_OCTET_STREAM)
                .body(new org.springframework.core.io.FileSystemResource(file));
    }
}

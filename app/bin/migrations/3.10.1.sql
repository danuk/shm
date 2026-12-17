CREATE TABLE IF NOT EXISTS shm_spool_dispatch_gate (
    queue_id BIGINT UNSIGNED NOT NULL PRIMARY KEY,
    next_at DATETIME(6) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS shm_spool_accounting_outbox (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
    event_type ENUM('stat','queue') NOT NULL,
    stat_date DATE DEFAULT NULL,
    kind VARCHAR(32) DEFAULT NULL,
    field VARCHAR(64) DEFAULT NULL,
    stat_value DECIMAL(12,2) DEFAULT NULL,
    queue_id BIGINT UNSIGNED DEFAULT NULL,
    task_status VARCHAR(16) DEFAULT NULL,
    is_terminal TINYINT UNSIGNED DEFAULT NULL,
    event_at DATETIME(6) NOT NULL,
    KEY idx_shm_outbox_type (event_type,id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Allow an upgrade from the deployed standalone V2 hotfix.
SET @shm_dispatch_index = (
    SELECT COUNT(*) FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'spool'
      AND index_name = 'idx_shm_spool_dispatch'
);
SET @shm_dispatch_ddl = IF(@shm_dispatch_index = 0,
    'ALTER TABLE spool ADD INDEX idx_shm_spool_dispatch (queue_id,prio,id,status,executed,`delayed`), ALGORITHM=INPLACE, LOCK=NONE',
    'SET @shm_dispatch_index = @shm_dispatch_index');
PREPARE shm_dispatch_stmt FROM @shm_dispatch_ddl;
EXECUTE shm_dispatch_stmt;
DEALLOCATE PREPARE shm_dispatch_stmt;

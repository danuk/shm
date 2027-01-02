CREATE TABLE IF NOT EXISTS `integrations` (
  `name` varchar(255) COLLATE utf8mb4_bin NOT NULL,
  `form` json NOT NULL,
  `data` json NOT NULL,
  `source_url` text,
  `downloaded_at` datetime DEFAULT NULL,
  `updated_at` datetime NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  `access_key` varchar(128) NOT NULL,
  PRIMARY KEY (`name`),
  CONSTRAINT `integrations_valid_name` CHECK (
    `name` NOT IN ('', '.', '..') AND NOT REGEXP_LIKE(`name`, '[[:cntrl:]]|^[[:space:]]|[[:space:]]$')
    AND LOCATE('/', `name`) = 0 AND LOCATE(CHAR(92), `name`) = 0
  )
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

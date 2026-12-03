BEGIN;

INSERT IGNORE INTO `config` (`key`, `value`) VALUES ('api', JSON_OBJECT());

-- Existing API values take precedence over older billing settings.
UPDATE `config`
SET `value` = JSON_INSERT(COALESCE(`value`, JSON_OBJECT()), '$.allow_user_register', JSON_EXTRACT(`value`, '$.allow_user_register_api'))
WHERE `key` = 'api' AND JSON_CONTAINS_PATH(`value`, 'one', '$.allow_user_register_api');

UPDATE `config`
SET `value` = JSON_INSERT(COALESCE(`value`, JSON_OBJECT()), '$.allow_user_auth', JSON_EXTRACT(`value`, '$.allow_user_auth_api'))
WHERE `key` = 'api' AND JSON_CONTAINS_PATH(`value`, 'one', '$.allow_user_auth_api');

UPDATE `config` AS api JOIN `config` AS billing ON billing.`key` = 'billing'
SET api.`value` = JSON_INSERT(COALESCE(api.`value`, JSON_OBJECT()), '$.allow_user_register', JSON_EXTRACT(billing.`value`, '$.allow_user_register_api'))
WHERE api.`key` = 'api' AND JSON_CONTAINS_PATH(billing.`value`, 'one', '$.allow_user_register_api');

UPDATE `config` AS api JOIN `config` AS billing ON billing.`key` = 'billing'
SET api.`value` = JSON_INSERT(COALESCE(api.`value`, JSON_OBJECT()), '$.allow_user_auth', JSON_EXTRACT(billing.`value`, '$.allow_user_auth_api'))
WHERE api.`key` = 'api' AND JSON_CONTAINS_PATH(billing.`value`, 'one', '$.allow_user_auth_api');

UPDATE `config` AS api JOIN `config` AS billing ON billing.`key` = 'billing'
SET api.`value` = JSON_INSERT(COALESCE(api.`value`, JSON_OBJECT()), '$.allow_user_register_captcha', JSON_EXTRACT(billing.`value`, '$.allow_user_register_captcha'))
WHERE api.`key` = 'api' AND JSON_CONTAINS_PATH(billing.`value`, 'one', '$.allow_user_register_captcha');

UPDATE `config` AS api JOIN `config` AS billing ON billing.`key` = 'billing'
SET api.`value` = JSON_INSERT(COALESCE(api.`value`, JSON_OBJECT()), '$.captcha_secret', JSON_EXTRACT(billing.`value`, '$.captcha_secret'))
WHERE api.`key` = 'api' AND JSON_CONTAINS_PATH(billing.`value`, 'one', '$.captcha_secret');

UPDATE `config` AS api JOIN `config` AS billing ON billing.`key` = 'billing'
SET api.`value` = JSON_INSERT(COALESCE(api.`value`, JSON_OBJECT()), '$.allow_user_register_email', JSON_EXTRACT(billing.`value`, '$.allow_user_register_email'))
WHERE api.`key` = 'api' AND JSON_CONTAINS_PATH(billing.`value`, 'one', '$.allow_user_register_email');

UPDATE `config` AS api JOIN `config` AS billing ON billing.`key` = 'billing'
SET api.`value` = JSON_INSERT(COALESCE(api.`value`, JSON_OBJECT()), '$.register_email_validation', JSON_EXTRACT(billing.`value`, '$.register_email_validation'))
WHERE api.`key` = 'api' AND JSON_CONTAINS_PATH(billing.`value`, 'one', '$.register_email_validation');

UPDATE `config`
SET `value` = JSON_REMOVE(`value`, '$.allow_user_register_api', '$.allow_user_auth_api')
WHERE `key` = 'api';

UPDATE `config`
SET `value` = JSON_REMOVE(`value`, '$.allow_user_register_api', '$.allow_user_auth_api',
    '$.allow_user_register_captcha', '$.captcha_secret', '$.allow_user_register_email', '$.register_email_validation')
WHERE `key` = 'billing';

COMMIT;
